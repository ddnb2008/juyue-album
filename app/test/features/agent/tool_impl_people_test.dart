import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_people.dart';

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  void seed() {
    // Photos
    db.photoMeta.upsert(h.makePhoto('pA'));
    db.photoMeta.upsert(h.makePhoto('pB'));
    db.photoMeta.upsert(h.makePhoto('pC'));
    db.photoMeta.upsert(h.makePhoto('pD', deleted: true));

    // p0001 妈妈: faces on pA and pB (2 live photos)
    db.faceDao.insertPerson(PersonRow(
      id: 'p0001',
      name: '妈妈',
      centroid: Float32List(512),
      size: 2,
    ));
    db.faceDao.insertFaces([h.makeFace('fA0', 'pA', 'p0001')], photoId: 'pA');
    db.faceDao.insertFaces([h.makeFace('fB0', 'pB', 'p0001')], photoId: 'pB');

    // p0002 unnamed: face on pC (1 live photo)
    db.faceDao.insertPerson(PersonRow(
      id: 'p0002',
      centroid: Float32List(512),
      size: 1,
    ));
    db.faceDao.insertFaces([h.makeFace('fC0', 'pC', 'p0002')], photoId: 'pC');

    // p0003 unnamed: face on pD (soft-deleted photo → photoIdsOfPerson returns empty)
    db.faceDao.insertPerson(PersonRow(
      id: 'p0003',
      centroid: Float32List(512),
      size: 1,
    ));
    db.faceDao.insertFaces([h.makeFace('fD0', 'pD', 'p0003')], photoId: 'pD');
  }

  Future<ToolOutcome> runTool(
      String name, Map<String, dynamic> args, ToolDeps deps) async {
    final tool = peopleTools.firstWhere((t) => t.name == name);
    return tool.handler(args, deps);
  }

  test('list_people：只列有存活照片的人物，含编号与张数', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('list_people', {}, deps);
    expect(out.text, contains('p0001 | 妈妈 | 2 张'));
    expect(out.text, contains('人物2 | 1 张')); // K2：未命名只打称呼
    expect(out.text, isNot(contains('未命名'))); // p 编号未命名不再打「未命名」
    expect(out.text, isNot(contains('p0002'))); // K2：未命名人物的 p 编号不出行
    expect(out.text.contains('p0003'), isFalse); // 全软删不列
  });

  test('list_people：空 DB → 友好提示', () async {
    final deps = h.toolDeps(db);
    final out = await runTool('list_people', {}, deps);
    expect(out.text, contains('还没有识别人物'));
    expect(out.text, contains('相册页点「扫描照片」'));
    expect(out.text, isNot(contains('设置里')));
  });

  test('find_photos_by_person：名字命中 → candidateIds+缩略图', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('find_photos_by_person', {'person': '妈妈'}, deps);
    expect(out.candidateIds, containsAll(['pA', 'pB']));
    expect(out.showPhotoIds, isNotEmpty); // ≤9 展示规则沿用
  });

  // ---- A5（2026-11-15）：find_photos_by_person 改 exifTime 降序 ----

  PhotoMeta photoAt(String id, DateTime? t) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: t,
      );

  test('find_photos_by_person：exifTime 降序（最新在前）+ 无时间恒末位 + 同秒 id 升序', () async {
    seed();
    db.photoMeta.upsert(photoAt('pNew', DateTime(2026, 8, 1)));
    db.photoMeta.upsert(photoAt('pOld', DateTime(2025, 1, 1)));
    db.photoMeta.upsert(photoAt('pT2', DateTime(2026, 7, 16))); // 与 pA 同秒
    db.photoMeta.upsert(photoAt('pNo', null)); // 无拍摄时间
    db.faceDao.insertFaces(
        [h.makeFace('fNew', 'pNew', 'p0001')], photoId: 'pNew');
    db.faceDao.insertFaces(
        [h.makeFace('fOld', 'pOld', 'p0001')], photoId: 'pOld');
    db.faceDao.insertFaces(
        [h.makeFace('fT2', 'pT2', 'p0001')], photoId: 'pT2');
    db.faceDao.insertFaces(
        [h.makeFace('fNo', 'pNo', 'p0001')], photoId: 'pNo');

    final deps = h.toolDeps(db);
    final out =
        await runTool('find_photos_by_person', {'person': '妈妈'}, deps);
    // pNew(2026-08) > 同秒组{pA,pB,pT2}（id 升序）> pOld(2025) > pNo(null 恒末)
    expect(out.candidateIds, ['pNew', 'pA', 'pB', 'pT2', 'pOld', 'pNo']);
    expect(out.text, contains('按时间从新到旧'));
    // 展示位只有前 9：降序保证用户看到的是最新的（此前字典序会被最旧的占满）
    expect(out.showPhotoIds.first, 'pNew');
  });

  test('find_photos_by_person：未命名编号 p0002 命中', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('find_photos_by_person', {'person': 'p0002'}, deps);
    expect(out.candidateIds, ['pC']);
  });

  test('find_photos_by_person：无命中 → 指引下一步，不回全量花名册（#82）', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('find_photos_by_person', {'person': '不存在'}, deps);
    expect(out.text, contains('没找到'));
    expect(out.text, contains('list_people')); // 指引模型下一步自查
    expect(out.text.contains('妈妈'), isFalse); // 错误路径不再全量披露花名册
  });

  test('name_person：命名成功 + 再按新名可查', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'p0002', 'name': '小明'}, deps);
    expect(out.text, contains('小明'));
    final after = await runTool('find_photos_by_person', {'person': '小明'}, deps);
    expect(after.candidateIds, ['pC']);
  });

  test('name_person：空名拒绝', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'p0002', 'name': '  '}, deps);
    expect(out.text, contains('名字不能为空'));
  });

  test('name_person rejects duplicate name with Chinese error', () async {
    // 准备：p0030 已命名「小明」，p0031 未命名
    db.faceDao.insertPerson(PersonRow(
        id: 'p0030', name: '小明', centroid: Float32List(512), size: 5));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0031', name: null, centroid: Float32List(512), size: 1));
    db.photoMeta.upsert(h.makePhoto('mx'));
    db.photoMeta.upsert(h.makePhoto('my'));
    db.faceDao.insertFaces([h.makeFace('mx#0', 'mx', 'p0030')], photoId: 'mx');
    db.faceDao.insertFaces([h.makeFace('my#0', 'my', 'p0031')], photoId: 'my');
    final deps = h.toolDeps(db);
    final result = await runTool('name_person', {'person': 'p0031', 'name': '小明'}, deps);
    expect(result.text, contains('已有同名人物'));
    // p0031 名字未变
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0031').name, isNull);
  });

  test('find_photos_by_person returns disambiguation on duplicate names', () async {
    // 准备：两位同名「小明」
    db.faceDao.insertPerson(PersonRow(
        id: 'p0040', name: '小明', centroid: Float32List(512), size: 5));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0041', name: '小明', centroid: Float32List(512), size: 3));
    db.photoMeta.upsert(h.makePhoto('ma'));
    db.photoMeta.upsert(h.makePhoto('mb'));
    db.faceDao.insertFaces([h.makeFace('ma#0', 'ma', 'p0040')], photoId: 'ma');
    db.faceDao.insertFaces([h.makeFace('mb#0', 'mb', 'p0041')], photoId: 'mb');
    final deps = h.toolDeps(db);
    final result = await runTool('find_photos_by_person', {'person': '小明'}, deps);
    expect(result.text, contains('找到多位匹配'));
    expect(result.text, contains('p0040'));
    expect(result.text, contains('p0041'));
  });

  test('B1-6：多位匹配每行附首图日期，无时间显示无时间', () async {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0060', name: '同名', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0061', name: '同名', centroid: Float32List(512), size: 1));
    final dated = PhotoMeta(
        id: 'md',
        path: '/tmp/md.jpg',
        sha256: 'sha-md',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16));
    final noTime = PhotoMeta(
        id: 'mn',
        path: '/tmp/mn.jpg',
        sha256: 'sha-mn',
        modality: MediaModality.photo,
        timeSource: TimeSource.none);
    db.photoMeta.upsert(dated);
    db.photoMeta.upsert(noTime);
    db.faceDao.insertFaces([h.makeFace('md#0', 'md', 'p0060')], photoId: 'md');
    db.faceDao.insertFaces([h.makeFace('mn#0', 'mn', 'p0061')], photoId: 'mn');
    final out = await runTool(
        'find_photos_by_person', {'person': '同名'}, h.toolDeps(db));
    expect(out.text, contains('p0060 | 同名 | 1 张 | 首图 2026-07-16'));
    expect(out.text, contains('p0061 | 同名 | 1 张 | 首图 无时间'));
  });

  test('name_person deletes face_ask key on success', () async {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0050', name: null, centroid: Float32List(512), size: 1));
    db.photoMeta.upsert(h.makePhoto('mz'));
    db.faceDao.insertFaces([h.makeFace('mz#0', 'mz', 'p0050')], photoId: 'mz');
    // 预设 face_ask 键
    db.agentMemory.upsert('face_ask:p0050', '1');
    expect(db.agentMemory.get('face_ask:p0050'), isNotNull);
    // 命名
    final deps = h.toolDeps(db);
    final result = await runTool('name_person', {'person': 'p0050', 'name': '小红'}, deps);
    expect(result.text, contains('已把'));
    // 断言：键已删
    expect(db.agentMemory.get('face_ask:p0050'), isNull);
  });

  test('_resolvePerson id-prefix matching: p000 → all p000N', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('find_photos_by_person', {'person': 'p000'}, deps);
    expect(out.text, contains('找到多位匹配'));
    expect(out.text, contains('p0001'));
    expect(out.text, contains('人物2')); // K2：未命名的匹配行打称呼
    expect(out.text, isNot(contains('p0002'))); // K2：不出未命名人物的 p 编号
  });

  test('merge_persons：合并两位人物 → 出确认卡', () async {
    seed(); // p0001 妈妈(2张) + p0002 未命名(1张)
    final deps = h.toolDeps(db);
    final out = await runTool('merge_persons', {'person_a': '妈妈', 'person_b': 'p0002'}, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.action, 'merge_persons');
    expect(out.text, contains('等待用户确认'));
    expect(out.organizeProposal!.summary, contains('合并后不可撤销'));
    // DB 未变（只出卡）
    expect(db.faceDao.listPersons().length, 3); // p0001, p0002, p0003
  });

  test('merge_persons：同名拒绝', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('merge_persons', {'person_a': '妈妈', 'person_b': '妈妈'}, deps);
    expect(out.text, contains('同一人物'));
  });

  test('merge_persons：keep=规模大的；等大时 id 字典序小者', () async {
    seed(); // p0001 妈妈(2张) + p0002 未命名(1张)
    final deps = h.toolDeps(db);
    final out = await runTool('merge_persons', {'person_a': 'p0002', 'person_b': '妈妈'}, deps);
    expect(out.organizeProposal, isNotNull);
    // p0001 (妈妈, 2张) should be keepId (规模大)
    expect(out.organizeProposal!.targetPersonId, 'p0001');
    expect(out.organizeProposal!.sources.first.$1, 'p0002'); // dropId
  });

  test('remove_photo_from_person：移出成功 → 直接执行 + 回报', () async {
    seed(); // p0001 妈妈: pA, pB
    final deps = h.toolDeps(db);
    final out = await runTool('remove_photo_from_person', {'person': '妈妈', 'photo_id': 'pA'}, deps);
    expect(out.text, contains('已把该照片从'));
    expect(out.text, contains('移出'));
    expect(out.showPhotoIds, ['pA']);
    // 妈妈只剩 pB
    expect(db.faceDao.photoIdsOfPerson('p0001'), {'pB'});
    // __unassigned__ 接收了 pA 的脸
    expect(db.faceDao.photoIdsOfPerson('__unassigned__'), {'pA'});
  });

  test('remove_photo_from_person：移出置位 userTouched=1 且回执说明冻结', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool(
        'remove_photo_from_person', {'person': '妈妈', 'photo_id': 'pA'}, deps);
    expect(out.text, contains('已冻结该人物的自动归类'));
    expect(out.text, contains('后续扫描不会再把这些脸自动分回去'));
    final person = db.faceDao.listPersons().firstWhere((p) => p.id == 'p0001');
    expect(person.userTouched, isTrue, reason: '用户移出=冻结自动归类');
  });

  test('remove_photo_from_person：照片不属于该人物 → 错误', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('remove_photo_from_person', {'person': '妈妈', 'photo_id': 'pC'}, deps);
    expect(out.text, contains('不在该人物中'));
  });

  test('split_person：拆分 → 出确认卡', () async {
    seed(); // p0001 妈妈: pA, pB
    final deps = h.toolDeps(db);
    final out = await runTool('split_person', {'person': '妈妈', 'photo_ids': ['pA']}, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.action, 'split_person');
    expect(out.text, contains('等待用户确认'));
    // DB 未变
    expect(db.faceDao.photoIdsOfPerson('p0001'), {'pA', 'pB'});
  });

  test('split_person：同一照片多张脸一并拆出且有说明', () async {
    seed(); // 妈妈: pA(2 脸), pB(1 脸)
    db.faceDao.insertFaces(
        [h.makeFace('fA0', 'pA', 'p0001'), h.makeFace('fA1', 'pA', 'p0001')],
        photoId: 'pA');
    final deps = h.toolDeps(db);
    final out = await runTool(
        'split_person', {'person': '妈妈', 'photo_ids': ['pA']}, deps);
    expect(out.organizeProposal!.summary, contains('多张脸会一并拆出'));
    expect(out.organizeProposal!.summary, contains('1 张照片'));
    expect(out.organizeProposal!.splitPhotoIds, ['pA']);
    // 出卡阶段零写库
    expect(db.faceDao.facesOfPerson('p0001').length, 3);
  });

  test('split_person：photo_ids 都不属于该人物 → 错误', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('split_person', {'person': '妈妈', 'photo_ids': ['pC']}, deps);
    expect(out.text, contains('无有效照片'));
  });

  test('list_people 过滤 __unassigned__', () async {
    seed();
    ensureUnassignedPerson(db);
    db.faceDao.insertFaces([h.makeFace('fX0', 'pC', '__unassigned__')], photoId: 'pC');
    final deps = h.toolDeps(db);
    final out = await runTool('list_people', {}, deps);
    expect(out.text.contains('__unassigned__'), isFalse);
  });


  test('list_people 不受展示层单例过滤影响——agent 工具面见全量', () async {
    // person A: 2 live photos + frontal face → display + agent
    // person B: 1 live photo + frontal face → agent only (not display)
    db.photoMeta.upsert(h.makePhoto('tA1'));
    db.photoMeta.upsert(h.makePhoto('tA2'));
    db.photoMeta.upsert(h.makePhoto('tB1'));
    db.faceDao.insertPerson(PersonRow(
        id: 'pA01', name: '双照人', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'pB01', name: '单照人', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([h.makeFace('fA1', 'tA1', 'pA01')], photoId: 'tA1');
    db.faceDao.insertFaces([h.makeFace('fA2', 'tA2', 'pA01')], photoId: 'tA2');
    db.faceDao.insertFaces([h.makeFace('fB1', 'tB1', 'pB01')], photoId: 'tB1');
    final deps = h.toolDeps(db);
    final out = await runTool('list_people', {}, deps);
    // Agent tool surface must see BOTH (displayPersons is display-only)
    expect(out.text, contains('pA01'));
    expect(out.text, contains('双照人'));
    expect(out.text, contains('pB01'));
    expect(out.text, contains('单照人'));
  });

  // Task 4: comma-separated multi-name → group photo intersection
  test('find_photos_by_person：逗号分隔多人名 → 合影交集', () async {
    seed();
    // 加一位「爸爸」在 pA（与妈妈共享 pA）
    // 注意：insertFaces 会先 deleteFacesOfPhoto，所以必须把两位的脸一起插入
    db.faceDao.insertPerson(PersonRow(
        id: 'p0004', name: '爸爸', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([
      h.makeFace('fA0', 'pA', 'p0001'),  // 妈妈
      h.makeFace('fA1', 'pA', 'p0004'),  // 爸爸
    ], photoId: 'pA');

    final deps = h.toolDeps(db);
    final out = await runTool(
        'find_photos_by_person', {'person': '妈妈,爸爸'}, deps);
    expect(out.candidateIds, ['pA']); // 只有 pA 同时含两人
  });

  test('find_photos_by_person：多人无合影 → 友好提示并说明分两次查询', () async {
    seed();
    // 爸爸在 pX（与妈妈无共享照片）
    db.faceDao.insertPerson(PersonRow(
        id: 'p0004', name: '爸爸', centroid: Float32List(512), size: 1));
    db.photoMeta.upsert(h.makePhoto('pX'));
    db.faceDao.insertFaces([h.makeFace('fX', 'pX', 'p0004')], photoId: 'pX');

    final deps = h.toolDeps(db);
    final out = await runTool(
        'find_photos_by_person', {'person': '妈妈,爸爸'}, deps);
    expect(out.text, contains('没有同框合影'));
    expect(out.text, contains('分两次查询'));
  });

  test('B3-1：find_photos_by_person 描述披露同框交集与重名消歧', () async {
    final def = peopleTools.firstWhere((t) => t.name == 'find_photos_by_person');
    expect(def.description, contains('逗号=同时出现的合影（取同框交集）'));
    expect(def.description, contains('重名请先用 list_people 的称呼消歧'));
  });

  // ---- c4 批（2026-11-13 对抗审查长尾）----

  test('find_photos_by_person：多 token 指向同一人 → 澄清不折叠（#87）', () async {
    seed();
    final deps = h.toolDeps(db);
    // 「妈妈,p0001」两个 token 同指 p0001：不把整人相册当合影答案返回
    final out = await runTool('find_photos_by_person', {'person': '妈妈,p0001'}, deps);
    expect(out.text, contains('同一人物'));
    expect(out.candidateIds, isNull);
  });

  test('_resolvePerson：名字与他人编号同串 → 编号精确命中仍可寻址（#186）', () async {
    db.photoMeta.upsert(h.makePhoto('nA'));
    db.photoMeta.upsert(h.makePhoto('nB'));
    // pA00 的名字恰好是 pB01 的编号：旧逻辑两行互相卡死在多匹配里
    db.faceDao.insertPerson(PersonRow(
        id: 'pA00', name: 'pB01', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([h.makeFace('nA0', 'nA', 'pA00')], photoId: 'nA');
    db.faceDao.insertPerson(PersonRow(
        id: 'pB01', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([h.makeFace('nB0', 'nB', 'pB01')], photoId: 'nB');
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'pB01', 'name': '小明'}, deps);
    expect(out.text, contains('已把'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pB01').name, '小明');
  });

  test('name_person：前缀不精确命中 → 拒绝执行（#187）', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'p000', 'name': '小明'}, deps);
    expect(out.text, contains('没找到'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, isNull);
  });

  test('merge_persons：共享照片按并集计数不重复求和（#188）', () async {
    seed(); // 妈妈: pA, pB
    // 爸爸与妈妈共享 pA（旧口径 2+1=3，并集只有 {pA,pB}=2）
    db.faceDao.insertPerson(PersonRow(
        id: 'p0004', name: '爸爸', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([
      h.makeFace('fA0', 'pA', 'p0001'),
      h.makeFace('fA1', 'pA', 'p0004'),
    ], photoId: 'pA');
    final deps = h.toolDeps(db);
    final out = await runTool('merge_persons', {'person_a': '妈妈', 'person_b': '爸爸'}, deps);
    expect(out.organizeProposal!.summary, contains('合并后共 2 张'));
  });

  test('split_person：重复 id 去重、全拆拒绝（#190）', () async {
    seed(); // 妈妈: pA, pB
    final deps = h.toolDeps(db);
    // 全拆（去重后 pA+pB=全部）→ 拒绝留幽灵人物
    final out = await runTool(
        'split_person', {'person': '妈妈', 'photo_ids': ['pA', 'pA', 'pB', 'pB']}, deps);
    expect(out.text, contains('全部照片都拆出'));
    // 重复 id 折叠：只拆 pA 一张
    final out2 = await runTool('split_person', {'person': '妈妈', 'photo_ids': ['pA', 'pA']}, deps);
    expect(out2.organizeProposal!.splitPhotoIds, ['pA']);
    expect(out2.organizeProposal!.summary, contains('1 张照片'));
  });

  test('name_person：重名检查覆盖无活照片的人物行（#371）', () async {
    seed();
    // pX 行存在但无活照片（不在 livePersons），却占用「小明」这个名字
    db.faceDao.insertPerson(PersonRow(
        id: 'pX', name: '小明', centroid: Float32List(512), size: 0));
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'p0002', 'name': '小明'}, deps);
    expect(out.text, contains('已有同名人物'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, isNull);
  });

  test('name_person：换行/控制字符清洗 + 征询记忆清除披露（#40/#372）', () async {
    seed();
    final deps = h.toolDeps(db);
    final out = await runTool('name_person', {'person': 'p0002', 'name': '小\n明\x07'}, deps);
    // 落库名已剥换行/控制字符：花名册不再可被伪造行
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, '小明');
    // 副作用如实披露
    expect(out.text, contains('征询记忆'));
    expect(out.text, contains('没有撤销按钮'));
    expect(out.text, contains('共 1 张照片'));
  });

  // ---- K2（2026-11-26）：未命名人物统一称呼「人物N」 ----

  test('personLabel：名字优先；p+≥4 位数字的未命名=「人物N」；其余回落「未命名」', () {
    expect(personLabel('p0001', '妈妈'), '妈妈');
    expect(personLabel('p0002', null), '人物2');
    expect(personLabel('p0010', null), '人物10', reason: '整数部分，前导零去掉');
    expect(personLabel('p123456', ''), '人物123456', reason: '空名视同未命名');
    expect(personLabel('__unassigned__', null), '未命名', reason: '非 p 编号 id 回落');
    expect(personLabel('pA01', null), '未命名');
    expect(personLabel('p12', null), '未命名', reason: '不足 4 位数字');
  });

  test('K2：未命名人物按称呼「人物N」寻址——找照片与命名解析到同一 id', () async {
    seed();
    final deps = h.toolDeps(db);
    final found =
        await runTool('find_photos_by_person', {'person': '人物2'}, deps);
    expect(found.candidateIds, ['pC']);
    expect(found.text, contains('人物2'));
    final named = await runTool(
        'name_person', {'person': '人物2', 'name': '小红'}, deps);
    expect(named.text, contains('已把「人物2」命名为「小红」'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, '小红');
  });

  test('K2：名字档优先于称呼档——有人真叫「人物2」时称呼落在这位，p0002 仍可按 id 寻址', () async {
    seed();
    db.photoMeta.upsert(h.makePhoto('pE'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0009', name: '人物2', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([h.makeFace('fE0', 'pE', 'p0009')], photoId: 'pE');
    final deps = h.toolDeps(db);
    final byLabel =
        await runTool('find_photos_by_person', {'person': '人物2'}, deps);
    expect(byLabel.candidateIds, ['pE']);
    final byId =
        await runTool('find_photos_by_person', {'person': 'p0002'}, deps);
    expect(byId.candidateIds, ['pC']);
  });

  test('B3-1/writes-12：name_person 允许把本人自动称呼落为真名', () async {
    seed();
    final deps = h.toolDeps(db);
    final out =
        await runTool('name_person', {'person': 'p0002', 'name': '人物2'}, deps);
    expect(out.text, contains('已把「人物2」命名为「人物2」'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, '人物2');
    // 命名后名字档与称呼档都指向同一人，仍可寻址。
    final found =
        await runTool('find_photos_by_person', {'person': '人物2'}, deps);
    expect(found.candidateIds, ['pC']);
    expect(personLabel('p0002', '人物2'), '人物2');
  });

  test('B3-1/writes-12：把别人的自动称呼当名字被拒绝', () async {
    seed();
    final deps = h.toolDeps(db);
    // p0002 的自动称呼是「人物2」，给 p0001 起名「人物2」会撞车。
    final out =
        await runTool('name_person', {'person': 'p0001', 'name': '人物2'}, deps);
    expect(out.text, contains('已被别人占用'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0001').name, '妈妈');
    // p0002 仍无名，按「人物2」仍可寻址。
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0002').name, isNull);
    final found =
        await runTool('find_photos_by_person', {'person': '人物2'}, deps);
    expect(found.candidateIds, ['pC']);
  });

  test('B3-1：name_person 拒绝把其他人的带前导零称呼当名字', () async {
    seed();
    final deps = h.toolDeps(db);
    // 给 p0001 起名「人物03」：不是 p0001 的自动称呼（人物1），且与 p0003 撞车。
    final out2 =
        await runTool('name_person', {'person': 'p0001', 'name': '人物03'}, deps);
    expect(out2.text, contains('已被别人占用'));
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0001').name, '妈妈');
  });

  test('K2：name_person 回执对未命名人物不出 p 编号', () async {
    seed();
    final out = await runTool(
        'name_person', {'person': 'p0002', 'name': '小明'}, h.toolDeps(db));
    expect(out.text, contains('人物2'));
    expect(out.text, isNot(contains('p0002')));
  });

  test('K2：合并/移出回执对未命名人物用称呼，不出 p 编号', () async {
    seed();
    final deps = h.toolDeps(db);
    final merge = await runTool(
        'merge_persons', {'person_a': '妈妈', 'person_b': '人物2'}, deps);
    expect(merge.organizeProposal!.sources.single.$2, '人物2');
    expect(merge.organizeProposal!.summary, contains('「人物2」'));
    final removed = await runTool(
        'remove_photo_from_person', {'person': '人物2', 'photo_id': 'pC'}, deps);
    expect(removed.text, contains('从「人物2」移出'));
    expect(removed.text, isNot(contains('p0002')));
  });
}
