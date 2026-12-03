import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_loop.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_organize.dart';

import 'scripted_agent_channel.dart';
import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('tool_organize_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());
    for (final id in ['p1', 'p2', 'p3']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.clusterDao.replaceAll([
      (
        const ClusterRow(clusterId: 'c1', size: 2, named: 0),
        Float32List(8),
        const [('p1', 0.1), ('p2', 0.2)],
      ),
      (
        const ClusterRow(clusterId: 'c2', size: 1, named: 1),
        Float32List(8),
        const [('p3', 0.1)],
      ),
    ]);
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('create_album + add_to_album 闭环', () async {
    var out = await organize({'action': 'create_album', 'name': '青岛'}, deps);
    expect(out.text, contains('已建相册「青岛」，可在相册页查看。'));
    out = await organize({
      'action': 'add_to_album',
      'album': '青岛',
      'photo_ids': ['p1', 'p2'],
    }, deps);
    expect(out.text, contains('加入 2 张'));
    expect(db.userAlbum.albumPhotoIds(db.userAlbum.albumIdByName('青岛')!),
        ['p1', 'p2']);
  });

  test('空库 create_album 建空册回执如实说明还没照片（ids 非空原文不变）', () async {
    // 只留簇行、软删所有活照片（零活照片库）。
    db.photoMeta.markDeleted(['p1', 'p2', 'p3']);
    expect(db.photoMeta.count(), 0);
    final out = await organize({'action': 'create_album', 'name': '空册'}, deps);
    expect(out.text, contains('已建空相册「空册」'));
    expect(out.text, contains('库里还没有照片，扫描入库后再添加'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
    expect(db.userAlbum.albumPhotoIds(db.userAlbum.albumIdByName('空册')!), isEmpty);
  });

  test('非空库 create_album 原文不变；随建加图也不带空库提示', () async {
    // setUp 已种 p1/p2/p3 三张活照片（非空库）。
    final withLib = await organize({'action': 'create_album', 'name': '有照片'}, deps);
    expect(withLib.text, contains('已建相册「有照片」，可在相册页查看。'));
    expect(withLib.text, isNot(contains('库里还没有照片')));
  });

  test('create_album 带 photo_ids 时原文不变（不声称空相册）', () async {
    final withIds = await organize(
        {'action': 'create_album', 'name': '带图册', 'photo_ids': ['p1']}, deps);
    expect(withIds.text, contains('已建相册「带图册」（1 张）'));
    expect(withIds.text, isNot(contains('库里还没有照片')));
  });

  test('空库 rename_cluster/merge_clusters 零成员不出提案卡', () async {
    db.photoMeta.markDeleted(['p1', 'p2', 'p3']);
    expect(db.photoMeta.count(), 0);
    final rename = await organize({
      'action': 'rename_cluster', 'cluster_id': 'c1', 'name': '海边',
    }, deps);
    expect(rename.text, equals('该分类还没有照片，扫描完成后再整理'));
    expect(rename.organizeProposal, isNull);
    final merge = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'], 'target_cluster_id': 'c2',
    }, deps);
    expect(merge.text, equals('该分类还没有照片，扫描完成后再整理'));
    expect(merge.organizeProposal, isNull);
    // 簇行与成员关系原样保留（回退零写库）。
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(), {'c1', 'c2'});
  });

  test('同名相册报校验错误（不落半态）', () async {
    await organize({'action': 'create_album', 'name': '青岛'}, deps);
    final out = await organize({'action': 'create_album', 'name': '青岛'}, deps);
    expect(out.text, contains('校验错误'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
  });

  test('rename_cluster 生效', () async {
    // Top4：改名现已改为出提案不执行
    final out = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      'name': '海边',
    }, deps);
    expect(out.text, contains('整理提案卡'));
    expect(out.organizeProposal, isNotNull);
    expect(db.clusterDao.listAll().firstWhere((c) => c.clusterId == 'c1').name,
        isNull); // 未改名
  });

  test('merge_clusters 成员重指向 + 源簇删除 + 保留目标名', () async {
    // Top4：合并现已改为出提案不执行
    db.clusterDao.setName('c2', '海边', nameSrc: 'auto');
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out.text, contains('整理提案卡'));
    expect(out.organizeProposal, isNotNull);
    // 未执行：源簇还在，成员未迁移
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(), {'c1', 'c2'});
  });

  test('add_tags/remove_tags', () async {
    await organize({
      'action': 'add_tags',
      'photo_ids': ['p1'],
      'tags': ['青岛'],
    }, deps);
    expect(db.userAlbum.tagsOf('p1'), ['青岛']);
    await organize({
      'action': 'remove_tags',
      'photo_ids': ['p1'],
      'tags': ['青岛'],
    }, deps);
    expect(db.userAlbum.tagsOf('p1'), isEmpty);
  });

  test('坏 photo_id 报校验错误不落库', () async {
    final out = await organize({
      'action': 'add_tags',
      'photo_ids': ['ghost'],
      'tags': ['x'],
    }, deps);
    expect(out.text, contains('不存在'));
    expect(db.userAlbum.photoIdsWithTag('x'), isEmpty);
  });

  test('propose_cleanup 只产提案不动库', () async {
    final before = db.photoMeta.count(includeDeleted: true);
    final out = await proposeCleanup({
      'photo_ids': ['p1', 'p2'],
      'reason': '近重复组，p3 更清晰',
    }, deps);
    expect(out.proposal, isNotNull);
    expect(out.proposal!.photoIds, ['p1', 'p2']);
    expect(db.photoMeta.count(includeDeleted: true), before); // 未软删
    expect(out.text, contains('等待用户在确认卡上确认'));
  });

  test('propose_cleanup 空库硬门：拼 id 零卡零软删', () async {
    // 清空活照片（软删）后即使 id 曾存在也出不了卡。
    db.photoMeta.markDeleted(['p1', 'p2', 'p3']);
    expect(db.photoMeta.count(), 0);
    final out = await proposeCleanup({
      'photo_ids': ['p1', 'p2'],
      'reason': '硬凑',
    }, deps);
    expect(out.text, startsWith('校验错误：库内还没有照片'));
    expect(out.text, contains('相册页扫描入库'));
    expect(out.proposal, isNull);
    expect(db.photoMeta.count(includeDeleted: true), 3);
  });

  test('propose_cleanup 候选硬门：空交集拒绝、交集非空放行、null 旧调用原行为', () async {
    final roundDeps = ToolDeps(db: db, search: h.noSearch());
    roundDeps.roundCandidateIds = {'p1'};
    final miss = await proposeCleanup({
      'photo_ids': ['p2'],
      'reason': '不在候选',
    }, roundDeps);
    expect(miss.text, contains('不在本轮检索候选里'));
    expect(miss.proposal, isNull);
    final hit = await proposeCleanup({
      'photo_ids': ['p1', 'p2'],
      'reason': '来自候选',
    }, roundDeps);
    expect(hit.text, contains('已生成清理提案'));
    expect(hit.proposal!.photoIds, ['p1', 'p2']);
    // 空候选集快照也是有效集合：无交集一律拒。
    roundDeps.roundCandidateIds = const {};
    final emptyRound = await proposeCleanup({
      'photo_ids': ['p1'],
      'reason': '空候选',
    }, roundDeps);
    expect(emptyRound.text, contains('不在本轮检索候选里'));
    expect(emptyRound.proposal, isNull);
    // roundCandidateIds==null 的旧调用保持原行为。
    final legacy = await proposeCleanup({
      'photo_ids': ['p1'],
      'reason': '旧调用',
    }, deps);
    expect(legacy.proposal, isNotNull);
  });

  test('propose_cleanup 回执不带 id 列表（id 只在工具参数里）', () async {
    final out = await proposeCleanup({
      'photo_ids': ['p1', 'p2'],
      'reason': '近重复',
    }, deps);
    expect(out.text, isNot(contains('p1')));
    expect(out.text, isNot(contains('p2')));
    expect(out.proposal!.photoIds, ['p1', 'p2']); // 结构化数据仍在（确认卡要用）
  });

  test('rename/merge 回执不带裸簇 id', () async {
    final out1 = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      'name': '海边',
    }, deps);
    // Top4：回执在 organizeProposal.summary 里，卡面给用户看簇名
    expect(out1.organizeProposal!.summary, contains('海边'));
    expect(out1.organizeProposal!.summary, isNot(contains('c1')));
    db.clusterDao.setName('c2', '海边', nameSrc: 'auto');
    final out2 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out2.organizeProposal!.summary, contains('海边'));
    expect(out2.organizeProposal!.summary, isNot(contains('c2')));
  });

  test('rename 超长名透传具体校验错误（终审 MINOR①）', () async {
    final out = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      'name': '长' * 101,
    }, deps);
    expect(out.text, contains('过长'));
    expect(out.text, isNot(contains('必填')));
  });

  test('merge_clusters 拒自合并：target ∈ sources（P0 守卫）', () async {
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1', 'c2'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out.text, contains('target_cluster_id'));
    // 两簇行与成员关系原样保留（修复前 c2 行被 DELETE 致悬挂）
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(), {'c1', 'c2'});
    expect(db.clusterDao.memberIds('c1'), isNotEmpty);
    expect(db.clusterDao.memberIds('c2'), isNotEmpty);
  });

  test('photo_ids 超 999 拒绝（organize 与 propose_cleanup 双口）', () async {
    final many = List.generate(1000, (i) => 'p$i');
    final out1 = await organize(
        {'action': 'add_tags', 'photo_ids': many, 'tags': ['x']}, deps);
    expect(out1.text, contains('分批'));
    final out2 =
        await proposeCleanup({'photo_ids': many, 'reason': 'x'}, deps);
    expect(out2.text, contains('分批'));
  });

  test('photo_ids 999 张过护栏进存在性校验（非上限拦截）', () async {
    final ids = ['p1', 'p2', 'p3', ...List.generate(996, (i) => 'fake$i')];
    expect(ids.length, 999);
    final out = await organize(
        {'action': 'add_tags', 'photo_ids': ids, 'tags': ['x']}, deps);
    expect(out.text, contains('不存在'));
    expect(out.text, isNot(contains('分批')));
  });

  test('photo_ids 非数组：校验错误而非 TypeError（批次一挂账①/T12）', () async {
    final out = await organize({
      'action': 'add_tags',
      'photo_ids': 'p1,p2',
      'tags': ['x'],
    }, deps);
    expect(out.text, contains('校验错误'));
    expect(out.text, contains('photo_ids'));
    expect(db.userAlbum.photoIdsWithTag('x'), isEmpty);
  });

  test('tags 非数组同样安全兜底（T12）', () async {
    final out = await organize({
      'action': 'add_tags',
      'photo_ids': ['p1'],
      'tags': '青岛',
    }, deps);
    expect(out.text, contains('校验错误'));
    expect(db.userAlbum.tagsOf('p1'), isEmpty);
  });

  test('name 超 100 字拒绝且不落库（A16/T12）', () async {
    final out = await organize({'action': 'create_album', 'name': '非' * 101},
        deps);
    expect(out.text, contains('过长'));
    expect(db.userAlbum.listAlbums(), isEmpty);
  });

  test('name 控制字符被清洗（A16/T12）', () async {
    final out =
        await organize({'action': 'create_album', 'name': '青岛\x07trip'}, deps);
    expect(out.text, contains('已建相册「青岛trip」'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
  });

  test('reason 超 500 字拒绝 + 提案 id 去重保序（A16+批次四挂账①/T12）',
      () async {
    final out = await proposeCleanup({
      'photo_ids': ['p1', 'p1', 'p2'],
      'reason': '长' * 501,
    }, deps);
    expect(out.text, contains('过长'));
    expect(out.proposal, isNull);
    final out2 = await proposeCleanup({
      'photo_ids': ['p1', 'p1', 'p2'],
      'reason': '近重复',
    }, deps);
    expect(out2.proposal!.photoIds, ['p1', 'p2']); // 去重保序
    expect(out2.text, contains('2 张'));
  });

  // ---- B3 U2：remove_from_album / delete_album ----

  test('remove_from_album 出轻卡（splitPhotoIds 承载移出集，不落库）', () async {
    await organize({'action': 'create_album', 'name': 'A'}, deps);
    await organize({
      'action': 'add_to_album', 'album': 'A', 'photo_ids': ['p1', 'p2'],
    }, deps);
    final out = await organize({
      'action': 'remove_from_album', 'album': 'A', 'photo_ids': ['p1'],
    }, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.action, 'remove_from_album');
    expect(out.organizeProposal!.targetName, 'A');
    expect(out.organizeProposal!.splitPhotoIds, ['p1']);
    expect(out.organizeProposal!.albumId, db.userAlbum.albumIdByName('A'));
    expect(out.organizeProposal!.anchorMemberIds, ['p1']);
    expect(out.organizeProposal!.summary, contains('移出相册「A」'));
    expect(out.organizeProposal!.summary, contains('可撤销'));
    // 出卡不直执：成员行原样
    expect(db.userAlbum.albumPhotoIds(db.userAlbum.albumIdByName('A')!),
        ['p1', 'p2']);
  });

  test('remove_from_album：相册不存在提示先 create_album；照片不在相册校验错误',
      () async {
    final miss = await organize({
      'action': 'remove_from_album', 'album': '无', 'photo_ids': ['p1'],
    }, deps);
    expect(miss.text, contains('可先 create_album'));
    await organize({'action': 'create_album', 'name': 'A'}, deps);
    // TurnGuard：organize 动作被拒即本轮封禁——「照片不在相册」用新
    // guard（新一轮）验证，不受前半段「相册不存在」拒绝的封禁连坐。
    final deps2 = ToolDeps(db: db, search: h.noSearch());
    final out = await organize({
      'action': 'remove_from_album', 'album': 'A', 'photo_ids': ['p1'],
    }, deps2);
    expect(out.text, contains('校验错误'));
    expect(out.text, contains('不在相册「A」里'));
    expect(out.organizeProposal, isNull);
  });

  test('delete_album 出强卡（成员计数+不可恢复+照片本体不受影响+快照）', () async {
    await organize({
      'action': 'create_album', 'name': 'A', 'photo_ids': ['p1'],
    }, deps);
    final out = await organize({'action': 'delete_album', 'album': 'A'}, deps);
    expect(out.organizeProposal!.action, 'delete_album');
    expect(out.organizeProposal!.summary, contains('成员 1 张'));
    expect(out.organizeProposal!.summary, contains('不可恢复'));
    expect(out.organizeProposal!.summary, contains('照片本体不受影响'));
    expect(out.organizeProposal!.summary, contains('只能新建'));
    expect(out.organizeProposal!.summary, contains('本操作没有撤销按钮'));
    expect(out.organizeProposal!.summary, isNot(contains('（可重建）')));
    expect(out.organizeProposal!.summary, contains('重新加图的顺序会变'));
    expect(out.organizeProposal!.splitPhotoIds, ['p1']); // 重建快照
    expect(out.organizeProposal!.albumId, db.userAlbum.albumIdByName('A'));
    expect(out.organizeProposal!.anchorMemberIds, ['p1']);
    expect(db.userAlbum.listAlbums(), hasLength(1)); // 出卡不直执
  });

  test('delete_album：空相册正常出卡（0 成员）；相册不存在校验错误', () async {
    await organize({'action': 'create_album', 'name': '空'}, deps);
    final out = await organize({'action': 'delete_album', 'album': '空'}, deps);
    expect(out.organizeProposal!.summary, contains('成员 0 张'));
    final miss =
        await organize({'action': 'delete_album', 'album': '无'}, deps);
    expect(miss.text, contains('校验错误'));
    expect(miss.organizeProposal, isNull);
  });

  test('999 口共享：remove_from_album 1000 id 被运行时门拒绝（i1 不切块）',
      () async {
    await organize({'action': 'create_album', 'name': 'A'}, deps);
    final ids = [for (var i = 0; i < 1000; i++) 'x$i'];
    final out = await organize({
      'action': 'remove_from_album', 'album': 'A', 'photo_ids': ids,
    }, deps);
    expect(out.text, contains('上限 999'));
  });

  test('removePhotos DAO roundtrip（照片本体不动）', () async {
    await organize({
      'action': 'create_album', 'name': 'A', 'photo_ids': ['p1', 'p2', 'p3'],
    }, deps);
    final id = db.userAlbum.albumIdByName('A')!;
    db.userAlbum.removePhotos(id, ['p1', 'px']); // px 不在册=no-op
    expect(db.userAlbum.albumPhotoIds(id), ['p2', 'p3']);
  });

  test('buildAgentTools 全量 21 个且 name 唯一', () {
    // T5（2026-11-14）：+list_events/list_memories 两只读工具，16→18。
    // B3 U1：+share_photos，19→20；T10：+suggest_action，20→21。
    final tools = buildAgentTools();
    expect(tools.length, 21);
    expect(tools.map((t) => t.name).toSet().length, 21);
    for (final t in tools) {
      expect(t.toWire()['type'], 'function');
    }
  });

  test('21 工具名→风险档逐名对齐', () {
    // T1 B2 批：21 个工具逐名断言风险等级，且 toWire() 不含 risk 字段。
    final expected = <String, ToolRisk>{
      'query_photos': ToolRisk.read,
      'library_overview': ToolRisk.read,
      'search_photos': ToolRisk.read,
      'find_duplicates': ToolRisk.read,
      'view_photos': ToolRisk.read,
      'show_photos': ToolRisk.read,
      'get_photo_details': ToolRisk.read,
      'propose_cleanup': ToolRisk.cleanup,
      'organize': ToolRisk.mutate,
      'set_favorite': ToolRisk.mutate,
      'list_people': ToolRisk.read,
      'find_photos_by_person': ToolRisk.read,
      'name_person': ToolRisk.mutate,
      'merge_persons': ToolRisk.mutate,
      'remove_photo_from_person': ToolRisk.mutate,
      'split_person': ToolRisk.mutate,
      'list_events': ToolRisk.read,
      'list_memories': ToolRisk.read,
      'find_similar': ToolRisk.read,
      'share_photos': ToolRisk.read,
      'suggest_action': ToolRisk.read,
    };
    final tools = buildAgentTools();
    expect(tools.length, 21);
    for (final t in tools) {
      expect(t.risk, expected[t.name], reason: '${t.name} 风险档不匹配');
      expect(t.toWire().containsKey('risk'), isFalse,
          reason: '${t.name} toWire() 不应含 risk 字段');
    }
  });

  test('propose 产出的 proposal 带唯一 id（T23/F7-03）', () async {
    final out1 = await proposeCleanup({
      'photo_ids': ['p1'],
      'reason': 'r1',
    }, deps);
    final out2 = await proposeCleanup({
      'photo_ids': ['p2'],
      'reason': 'r2',
    }, deps);
    expect(out1.proposal!.id, isNotEmpty);
    expect(out2.proposal!.id, isNotEmpty);
    expect(out1.proposal!.id, isNot(out2.proposal!.id));
  });

  test('merge_clusters 回执携带源簇真名（缺陷⑨）', () async {
    db.clusterDao.setName('c1', '甲簇', nameSrc: 'auto');
    db.clusterDao.setName('c2', '乙簇', nameSrc: 'auto');
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    // Top4：回执在 organizeProposal.summary 里
    expect(out.organizeProposal!.summary, contains('甲簇'));
    expect(out.organizeProposal!.summary, contains('乙簇'));
    expect(out.organizeProposal!.summary, contains('合并后约 3 张'));
  });

  test('merge_clusters 多源回执全部源簇真名（缺陷⑨）', () async {
    db.clusterDao.setName('c1', '甲簇', nameSrc: 'auto');
    db.clusterDao.setName('c2', '乙簇', nameSrc: 'auto');
    // 加第三个簇 c3
    for (final id in ['p4', 'p5']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.clusterDao.replaceAll([
      (
        const ClusterRow(clusterId: 'c1', size: 1, named: 1),
        Float32List(8),
        const [('p1', 0.1)],
      ),
      (
        const ClusterRow(clusterId: 'c2', size: 1, named: 1),
        Float32List(8),
        const [('p3', 0.1)],
      ),
      (
        const ClusterRow(clusterId: 'c3', size: 2, named: 1),
        Float32List(8),
        const [('p4', 0.1), ('p5', 0.1)],
      ),
    ]);
    db.clusterDao.setName('c1', '甲簇', nameSrc: 'auto');
    db.clusterDao.setName('c2', '乙簇', nameSrc: 'auto');
    db.clusterDao.setName('c3', '丙簇', nameSrc: 'auto');
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1', 'c3'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out.organizeProposal!.summary, contains('甲簇'));
    expect(out.organizeProposal!.summary, contains('丙簇'));
    expect(out.organizeProposal!.summary, contains('乙簇'));
    expect(out.organizeProposal!.summary, contains('合并后约 4 张'));
  });

  test('merge_clusters 未命名源簇回退 id（缺陷⑨）', () async {
    db.clusterDao.setName('c2', '乙簇', nameSrc: 'auto');
    // c1 保持未命名
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    // Top4：未命名簇显示为「（无名）」
    expect(out.organizeProposal!.summary, contains('（无名）'));
    expect(out.organizeProposal!.summary, contains('乙簇'));
  });

  test('merge 下沉 DAO：size 回填与回执均滤软删（批次二挂账①/T17）', () async {
    db.photoMeta.markDeleted(['p2']); // c1 活成员只剩 p1
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    // Top4：回执在 organizeProposal.summary 里，软删不计
    expect(out.organizeProposal!.summary, contains('合并后约 2 张')); // p1 + p3（软删 p2 不计）
    // 注意：未执行，size 未回填（DAO 层逻辑已验证）
  });

  // ---- 缺陷⑧：organize 轮内校验错误硬拦（工具级，per-send 生命周期）----

  test('缺陷⑧：校验错误后同轮同动作硬拦（洗钱拦，P2-32：按action细分）', () async {
    // 第一次：自合并（target ∈ sources）→ 校验错误
    final out1 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1', 'c2'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out1.text, contains('校验错误'));
    expect(out1.text, contains('target_cluster_id'));

    // 第二次：同动作不同参数（合法合并），但应被硬拦
    final out2 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out2.text, contains('本轮该动作已因参数校验被拒'));
    expect(out2.text, contains('如实向用户说明被拒原因'));
    expect(out2.text, isNot(contains('已合并')));

    // DB 无合并：两簇行与成员关系原样保留
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(),
        {'c1', 'c2'});
    expect(db.clusterDao.memberIds('c1'), isNotEmpty);
    expect(db.clusterDao.memberIds('c2'), isNotEmpty);
  });

  test('缺陷⑧：无错不拦——同轮连续合法合并都成功（Top4：现改出提案不执行）', () async {
    // 加第三个簇 c3
    for (final id in ['p4', 'p5']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.clusterDao.replaceAll([
      (
        const ClusterRow(clusterId: 'c1', size: 1, named: 0),
        Float32List(8),
        const [('p1', 0.1)],
      ),
      (
        const ClusterRow(clusterId: 'c2', size: 1, named: 0),
        Float32List(8),
        const [('p3', 0.1)],
      ),
      (
        const ClusterRow(clusterId: 'c3', size: 2, named: 0),
        Float32List(8),
        const [('p4', 0.1), ('p5', 0.1)],
      ),
    ]);

    // 第一次合法合并：c1 → c2（现出提案不执行）
    final out1 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out1.text, contains('整理提案卡'));
    expect(out1.organizeProposal, isNotNull);

    // 第二次合法合并：c3 → c2（无错不拦）
    final out2 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c3'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out2.text, contains('整理提案卡'));
    expect(out2.organizeProposal, isNotNull);

    // DB 状态：未执行，三簇都在
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(), {'c1', 'c2', 'c3'});
  });

  test('缺陷⑧：不跨轮——新 ToolDeps 后第一次合法合并成功（Top4：现出提案不执行）', () async {
    // 第一次：校验错误
    final out1 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1', 'c2'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out1.text, contains('校验错误'));

    // 模拟新一轮 send：新 ToolDeps（新 turnGuard）
    final newDeps = ToolDeps(db: db, search: h.noSearch());
    final out2 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1'],
      'target_cluster_id': 'c2',
    }, newDeps);
    expect(out2.text, contains('整理提案卡'));
    expect(out2.organizeProposal, isNotNull);
  });

  test('缺陷⑧ + P2-32：校验错误仅封禁该动作，其他动作仍可执行', () async {
    final out1 = await organize({'action': 'unknown_action'}, deps);
    expect(out1.text, contains('校验错误'));
    expect(out1.text, contains('action 必须是'));

    // create_album 是不同动作，不受影响
    final out2 = await organize({
      'action': 'create_album',
      'name': '测试相册',
    }, deps);
    expect(out2.text, contains('已建相册'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
  });

  test('缺陷⑧ + P2-32：缺参仅封禁该动作', () async {
    final out1 = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      // 缺 name
    }, deps);
    expect(out1.text, contains('校验错误'));

    // create_album 是不同动作，不受影响
    final out2 = await organize({
      'action': 'create_album',
      'name': '测试相册',
    }, deps);
    expect(out2.text, contains('已建相册'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
  });

  test('缺陷⑧ + P2-32：簇不存在仅封禁merge_clusters', () async {
    final out1 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['ghost_cluster'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out1.text, contains('校验错误'));
    expect(out1.text, contains('不存在'));

    // create_album 是不同动作，不受影响
    final out2 = await organize({
      'action': 'create_album',
      'name': '测试相册',
    }, deps);
    expect(out2.text, contains('已建相册'));
    expect(db.userAlbum.listAlbums(), hasLength(1));
  });

  test('缺陷⑧：propose_cleanup/query/view 不拦（范围仅 organize）', () async {
    // 第一次 organize 校验错误
    final out1 = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c1', 'c2'],
      'target_cluster_id': 'c2',
    }, deps);
    expect(out1.text, contains('校验错误'));

    // propose_cleanup 不受影响
    final outCleanup = await proposeCleanup({
      'photo_ids': ['p1'],
      'reason': '测试理由',
    }, deps);
    expect(outCleanup.proposal, isNotNull);
    expect(outCleanup.text, contains('等待用户在确认卡上确认'));
  });

  // ---- Task 1: organize 分级确认——merge/rename 出提案不执行 ----

  test('merge_clusters 出提案不执行：cluster 表零改动', () async {
    db.clusterDao.setName('c1', '海边', nameSrc: 'auto');
    db.clusterDao.setName('c2', '赶海', nameSrc: 'auto');
    final out = await organize({
      'action': 'merge_clusters',
      'source_cluster_ids': ['c2'],
      'target_cluster_id': 'c1',
    }, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.action, 'merge');
    expect(out.organizeProposal!.summary, contains('海边'));
    expect(out.organizeProposal!.summary, contains('不可撤销'));
    expect(db.clusterDao.nameOf('c2'), '赶海'); // 未执行：源簇行还在
    expect(db.clusterDao.listAll().map((c) => c.clusterId).toSet(), {'c1', 'c2'});
  });

  test('rename_cluster 出提案不执行', () async {
    db.clusterDao.setName('c1', '海边', nameSrc: 'auto');
    final out = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      'name': '青岛海边',
    }, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.action, 'rename');
    expect(out.organizeProposal!.newName, '青岛海边');
    expect(out.organizeProposal!.oldNameSrc, 'auto');
    expect(db.clusterDao.nameOf('c1'), '海边'); // 未执行
  });

  test('B3-5：rename_cluster 出卡快照原名来源（auto/user）', () async {
    db.clusterDao.setName('c1', '用户命名', nameSrc: 'user');
    final out = await organize({
      'action': 'rename_cluster',
      'cluster_id': 'c1',
      'name': '新名',
    }, deps);
    expect(out.organizeProposal, isNotNull);
    expect(out.organizeProposal!.oldName, '用户命名');
    expect(out.organizeProposal!.oldNameSrc, 'user');
    expect(db.clusterDao.nameSrcOf('c1'), 'user'); // 出卡不改库
  });

  test('低破坏动作仍直接执行（回归：add_tags）', () async {
    final out = await organize({
      'action': 'add_tags',
      'photo_ids': ['p1'],
      'tags': ['测试标签'],
    }, deps);
    expect(out.organizeProposal, isNull);
    expect(out.text, contains('已加标签'));
    expect(db.userAlbum.tagsOf('p1'), ['测试标签']);
  });

  test('A3-2：旧轮活跃位下真实 organize 写路经 dispatch 被拦、库零写入', () async {
    final stale = ToolDeps(db: db, search: h.noSearch())..isRoundActive = false;
    final defs = [organizeAndProposeTools.firstWhere((t) => t.name == 'organize')];
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c-stale', name: 'organize', arguments: '{"action":"add_tags","photo_ids":["p1"],"tags":["迟到标签"]}'),
      ]),
      resp(content: '终答'),
    ]));
    final loop = AgentLoop(
      client: ch,
      tools: stale,
      thumbDataUri: (id) async => null,
      defs: defs,
      toolTimeout: const Duration(seconds: 5),
    );
    final events = await loop.run('新轮', const []).toList();
    final toolMsg = events.whereType<LoopDone>().single.newHistory
        .firstWhere((m) => m['role'] == 'tool')['content'] as String;
    expect(toolMsg, contains('本轮已被新消息取代，该操作未执行；请在新回合重试'));
    expect(db.userAlbum.tagsOf('p1'), isEmpty, reason: '旧轮写路不得落库');
  });

  // ---- Task 1: move_photo + TurnGuard 按 action 细分 ----

  test('move_photo 直行无提案卡', () async {
    db.clusterDao.setName('c1', '海边', nameSrc: 'auto');
    db.clusterDao.setName('c2', '赶海', nameSrc: 'auto');
    final out = await organize({
      'action': 'move_photo',
      'photo_id': 'p1',
      'target_cluster_id': 'c2',
    }, deps);
    expect(out.organizeProposal, isNull);
    expect(out.text, contains('海边'));
    expect(out.text, contains('赶海'));
    expect(out.showPhotoIds, equals(['p1']), reason: 'move_photo 填 showPhotoIds=[该照片]');
    expect(db.clusterDao.clusterOf('p1'), 'c2');
  });

  test('move_photo 无效 photo_id 给校验错误', () async {
    final out = await organize({
      'action': 'move_photo',
      'photo_id': 'no-such-id',
      'target_cluster_id': 'c1',
    }, deps);
    expect(out.text, contains('校验错误'));
  });

  test('set_favorite 幻觉 id：真实计数 + 忽略只报数量，真实照片实际落库', () async {
    final out = await setFavorite({'photo_ids': ['p1', 'ghost-id']}, deps);
    expect(out.text, contains('已收藏 1 张'), reason: '幻觉 id 不计入成功数');
    expect(out.text, contains('不存在已忽略 1 张'));
    expect(out.text, isNot(contains('ghost-id')));
    expect(out.text, isNot(contains('p')), reason: '回执不回显内部 id');
    expect(db.photoMeta.listAll().firstWhere((m) => m.id == 'p1').isFavorite,
        isTrue);
    // 取消收藏同款校验
    final out2 =
        await setFavorite({'photo_ids': ['p1', 'ghost-id'], 'favorite': false}, deps);
    expect(out2.text, contains('已取消收藏 1 张'));
    expect(out2.text, contains('不存在已忽略 1 张'));
    expect(out2.text, isNot(contains('p')));
  });

  test('create_album 坏 id 早退零写：相册列表长度不变', () async {
    final before = db.userAlbum.listAlbums().length;
    final out = await organize(
        {'action': 'create_album', 'name': '不该建', 'photo_ids': ['p1', 'ghost-id']},
        deps);
    expect(out.text, contains('校验错误'));
    expect(db.userAlbum.listAlbums(), hasLength(before));
    expect(db.userAlbum.albumIdByName('不该建'), isNull);
  });

  test('TurnGuard 按 action 细分封禁', () async {
    final guard = TurnGuard();
    guard.rejectedActions.add('merge_clusters');
    // move_photo 未被封禁
    expect(guard.rejectedActions.contains('move_photo'), isFalse);
  });

  test('clusterOf 返回照片所属簇 id', () async {
    expect(db.clusterDao.clusterOf('p1'), 'c1');
    expect(db.clusterDao.clusterOf('p3'), 'c2');
    expect(db.clusterDao.clusterOf('no-such-photo'), isNull);
  });

  // R2-6：onLibraryWrite 库写刷新钩（记录器断言恰 1 次/失败 0 次）。
  group('R2-6 onLibraryWrite 工具面', () {
    late int bumps;
    late ToolDeps rec;
    setUp(() {
      bumps = 0;
      rec = ToolDeps(db: db, search: h.noSearch(),
          onLibraryWrite: () => bumps++);
    });

    test('create_album 成功恰 1 次', () async {
      final out = await organize({'action': 'create_album', 'name': '海'}, rec);
      expect(out.text, contains('已建相册「海」'));
      expect(bumps, 1);
    });

    test('create_album 含随建加图仍恰 1 次', () async {
      // 拆两例：createAlbum 的 id=ua_<毫秒时间戳>，同毫秒连建两册会撞
      // UNIQUE 约束（满载下同测试双 create 曾稳定复现），与断言无关。
      final out = await organize(
          {'action': 'create_album', 'name': '山', 'photo_ids': ['p1']}, rec);
      expect(out.text, contains('已建相册「山」'));
      expect(bumps, 1);
    });

    test('create_album 失败（重名）0 次', () async {
      await organize({'action': 'create_album', 'name': '海'}, rec);
      bumps = 0;
      final out = await organize({'action': 'create_album', 'name': '海'}, rec);
      expect(out.text, contains('校验错误'));
      expect(bumps, 0);
    });

    test('add_to_album 成功恰 1 次；相册不存在 0 次', () async {
      await organize({'action': 'create_album', 'name': '海'}, rec);
      bumps = 0;
      var out = await organize(
          {'action': 'add_to_album', 'album': '海', 'photo_ids': ['p1']}, rec);
      expect(out.text, contains('加入 1 张'));
      expect(bumps, 1);
      out = await organize(
          {'action': 'add_to_album', 'album': '不存在', 'photo_ids': ['p1']}, rec);
      expect(out.text, contains('校验错误'));
      expect(bumps, 1);
    });

    test('move_photo 成功恰 1 次；照片不存在 0 次', () async {
      var out = await organize({'action': 'move_photo',
          'photo_id': 'p1', 'target_cluster_id': 'c2'}, rec);
      expect(out.text, contains('已将照片'));
      expect(bumps, 1);
      out = await organize({'action': 'move_photo',
          'photo_id': 'zz', 'target_cluster_id': 'c2'}, rec);
      expect(out.text, contains('校验错误'));
      expect(bumps, 1);
    });

    test('set_favorite 活照片恰 1 次；无活照片（不存在 id）0 次', () async {
      var out = await setFavorite({'photo_ids': ['p1'], 'favorite': true}, rec);
      expect(out.text, contains('已收藏 1 张'));
      expect(bumps, 1);
      out = await setFavorite({'photo_ids': ['nope'], 'favorite': true}, rec);
      expect(out.text, contains('已收藏 0 张'));
      expect(bumps, 1);
    });
  });
  // ---- T4 B2 批：buildKeepReview 纯函数测试 ----
  group('buildKeepReview', () {
    PhotoMeta meta(String id,
        {bool fav = false,
        TimeSource ts = TimeSource.none,
        DateTime? exif,
        int w = 0,
        int h = 0}) {
      return PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 's-$id',
        modality: MediaModality.photo,
        isFavorite: fav,
        timeSource: ts,
        exifTime: exif,
        width: w,
        height: h,
      );
    }

    test('收藏优先 / exif 完备优先 / 像素优先 / 全平局 id 最小', () {
      // 收藏优先
      var r = buildKeepReview([
        meta('a'),
        meta('b', fav: true),
        meta('c'),
      ]);
      expect(r.keepIds, ['b']);
      expect(r.keepReasons['b'], '已收藏');
      expect(r.metadataPreview, contains('保留建议'));

      // exif 完备优先（无收藏时）
      r = buildKeepReview([
        meta('a', ts: TimeSource.exif, exif: DateTime(2026, 1, 1)),
        meta('b', ts: TimeSource.mtime),
        meta('c', ts: TimeSource.exif, exif: DateTime(2026, 6, 1)),
      ]);
      expect(r.keepIds, ['c']); // c 的 exif 更晚
      expect(r.keepReasons['c'], '拍摄时间更完整');

      // 像素优先（无收藏无 exif 时）
      r = buildKeepReview([
        meta('a', w: 100, h: 100),
        meta('b', w: 200, h: 200),
        meta('c', w: 50, h: 50),
      ]);
      expect(r.keepIds, ['b']);
      expect(r.keepReasons['b'], '分辨率更高');

      // 全平局 id 最小
      r = buildKeepReview([
        meta('z'),
        meta('a'),
        meta('m'),
      ]);
      expect(r.keepIds, ['a']);
      expect(r.keepReasons['a'], '同分按编号稳定选择');
    });

    test('D4-F1：等拍摄时间由面积裁定 → 理由不得虚报时间更完整', () {
      final r = buildKeepReview([
        meta('synth-eq-a',
            ts: TimeSource.exif,
            exif: DateTime(2026, 3, 1),
            w: 100,
            h: 100),
        meta('synth-eq-b',
            ts: TimeSource.exif,
            exif: DateTime(2026, 3, 1),
            w: 300,
            h: 200),
      ]);
      expect(r.keepIds, ['synth-eq-b']);
      expect(r.keepReasons['synth-eq-b'], '分辨率更高');
      expect(r.keepReasons['synth-eq-b'], isNot(contains('时间')));
    });

    test('D4-F1：fnTs 同刻但面积不同 → 理由按真实面积层', () {
      final r = buildKeepReview([
        meta('synth-fn-a',
            ts: TimeSource.fnTs,
            exif: DateTime(2026, 3, 1),
            w: 10,
            h: 10),
        meta('synth-fn-b',
            ts: TimeSource.fnTs,
            exif: DateTime(2026, 3, 1),
            w: 20,
            h: 20),
      ]);
      expect(r.keepIds, ['synth-fn-b']);
      expect(r.keepReasons['synth-fn-b'], '分辨率更高');
    });

    test('等拍摄时间且面积相同 → id 兜底理由不虚报时间', () {
      final r = buildKeepReview([
        meta('synth-tie-z',
            ts: TimeSource.exif,
            exif: DateTime(2026, 3, 1),
            w: 100,
            h: 100),
        meta('synth-tie-a',
            ts: TimeSource.exif,
            exif: DateTime(2026, 3, 1),
            w: 100,
            h: 100),
      ]);
      expect(r.keepIds, ['synth-tie-a']);
      expect(r.keepReasons['synth-tie-a'], '同分按编号稳定选择');
      expect(r.keepReasons['synth-tie-a'], isNot(contains('时间')));
    });

    test('单收藏胜者切换轮次后仍报收藏理由', () {
      var r = buildKeepReview([
        meta('synth-plain'),
        meta('synth-fav', fav: true),
      ]);
      expect(r.keepIds, ['synth-fav']);
      expect(r.keepReasons['synth-fav'], '已收藏');

      r = buildKeepReview([
        meta('synth-fav', fav: true),
        meta('synth-plain2', fav: true, w: 500, h: 500),
      ], favoritesWin: false);
      expect(r.keepIds, ['synth-plain2']);
      expect(r.keepReasons['synth-plain2'], '分辨率更高');
    });

    test('D4-F1：不等拍摄时间仍保留时间理由（回归）', () {
      final r = buildKeepReview([
        meta('synth-early', ts: TimeSource.exif, exif: DateTime(2026, 3, 1)),
        meta('synth-late', ts: TimeSource.exif, exif: DateTime(2026, 3, 2)),
      ]);
      expect(r.keepIds, ['synth-late']);
      expect(r.keepReasons['synth-late'], '拍摄时间更完整');

      // 时间真值有无也是时间层：有真值者保留时间理由。
      final r2 = buildKeepReview([
        meta('synth-notime', ts: TimeSource.mtime),
        meta('synth-hastime', ts: TimeSource.exif, exif: DateTime(2026, 3, 1)),
      ]);
      expect(r2.keepIds, ['synth-hastime']);
      expect(r2.keepReasons['synth-hastime'], '拍摄时间更完整');
    });

    test('D4-F1：双方无拍摄时间 → 胜者理由按面积或编号层，不虚报时间', () {
      final byArea = buildKeepReview([
        meta('synth-none-a', w: 10, h: 10),
        meta('synth-none-b', w: 20, h: 20),
      ]);
      expect(byArea.keepIds, ['synth-none-b']);
      expect(byArea.keepReasons['synth-none-b'], '分辨率更高');
      expect(byArea.keepReasons['synth-none-b'], isNot(contains('时间')));

      final byId = buildKeepReview([
        meta('synth-z'),
        meta('synth-a'),
      ]);
      expect(byId.keepIds, ['synth-a']);
      expect(byId.keepReasons['synth-a'], '同分按编号稳定选择');
      expect(byId.keepReasons['synth-a'], isNot(contains('时间')));
    });

    test('S13：查重 keep 命中时强制 survivor，理由/预览固定句零真实 id', () {
      final r = buildKeepReview(
        [meta('synth-member'), meta('synth-keep', fav: true)],
        dedupKeepIds: {'synth-member': 'synth-keep'},
      );
      expect(r.keepIds, ['synth-keep']);
      expect(r.keepReasons['synth-keep'], '查重判定保留（内容重复度更高）');
      expect(r.metadataPreview, contains('查重与元数据建议不同；默认按查重结果执行'));
      expect(r.metadataPreview, isNot(contains('synth-')));
      expect(r.keepReasons.values.every((v) => !v.contains('synth-')), isTrue);
    });

    test('S13：单项命中 keep 仍早退无建议，photoIds/selIds 口径不变', () {
      final r = buildKeepReview([meta('synth-only')],
          dedupKeepIds: {'synth-only': 'synth-only'});
      expect(r.keepIds, isEmpty);
      expect(r.keepReasons, isEmpty);
      expect(r.metadataPreview,
          '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签');
    });

    test('S13：无 keep/unknown keep 时元数据优先级逐字不变', () {
      final base = buildKeepReview([meta('synth-a'), meta('synth-b', fav: true)]);
      final miss = buildKeepReview([meta('synth-a'), meta('synth-b', fav: true)],
          dedupKeepIds: {'synth-other': 'synth-unknown'});
      expect(miss.keepIds, base.keepIds);
      expect(miss.keepReasons, base.keepReasons);
      expect(miss.metadataPreview, base.metadataPreview);
    });

    test('空集 → 全空输出', () {
      final r = buildKeepReview([]);
      expect(r.keepIds, isEmpty);
      expect(r.keepReasons, isEmpty);
      expect(r.metadataPreview, isEmpty);
    });

    test('D6-F1：单项 → 零预保留，keepIds/keepReasons 全空（提案全选可执行）', () {
      final r = buildKeepReview([meta('SYNTH-only')]);
      expect(r.keepIds, isEmpty);
      expect(r.keepReasons, isEmpty);
      expect(r.keepReasons.containsKey('SYNTH-only'), isFalse);
      expect(r.metadataPreview, contains('保留建议'));
    });

    test('理由短句不含真实内容字段（风控红线）', () {
      final r = buildKeepReview([
        meta('synth-001', fav: true),
        meta('synth-002'),
      ]);
      final reason = r.keepReasons.values.first;
      // 理由只含固定模板词，不含 id/路径/文件名/OCR/簇名
      expect(reason.length, lessThanOrEqualTo(20));
      expect(reason, isNot(contains('synth')));
      expect(reason, isNot(contains('/')));
      expect(reason, isNot(contains('.jpg')));
      // metadataPreview 也是固定模板
      expect(r.metadataPreview, '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签');
    });
  });

  // ---- T5 B2 批：proposeCleanup 保留建议集成测试 ----
  group('proposeCleanup keep review integration', () {
    test('合成夹具产出非空 keepIds 且与特定期望一致', () async {
      // 合成三张照片：p1 收藏、p2 高分辨率、p3 普通
      db.photoMeta.upsert(PhotoMeta(
        id: 'synth-keep-1',
        path: '/tmp/synth-keep-1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        isFavorite: true,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 1, 1),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'synth-keep-2',
        path: '/tmp/synth-keep-2.jpg',
        sha256: 's2',
        modality: MediaModality.photo,
        width: 4000,
        height: 3000,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 6, 1),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'synth-keep-3',
        path: '/tmp/synth-keep-3.jpg',
        sha256: 's3',
        modality: MediaModality.photo,
        timeSource: TimeSource.mtime,
      ));

      final out = await proposeCleanup({
        'photo_ids': ['synth-keep-1', 'synth-keep-2', 'synth-keep-3'],
        'reason': '近重复组合成测试',
      }, deps);

      expect(out.proposal, isNotNull);
      expect(out.proposal!.keepIds, isNotEmpty);
      // synth-keep-1 收藏优先
      expect(out.proposal!.keepIds, ['synth-keep-1']);
      expect(out.proposal!.keepReasons['synth-keep-1'], '已收藏');
      expect(out.proposal!.metadataPreview, contains('保留建议'));
    });

    test('坏 id/空集/校验失败路径零副作用且 keep 字段全空', () async {
      // 空集
      var out = await proposeCleanup({
        'photo_ids': [],
        'reason': '测试',
      }, deps);
      expect(out.text, contains('必填'));
      expect(out.proposal, isNull);

      // 坏 id
      out = await proposeCleanup({
        'photo_ids': ['ghost-id'],
        'reason': '测试',
      }, deps);
      expect(out.text, contains('不存在'));
      expect(out.proposal, isNull);

      // 超 999
      final many = List.generate(1000, (i) => 'p$i');
      out = await proposeCleanup({
        'photo_ids': many,
        'reason': '测试',
      }, deps);
      expect(out.text, contains('分批'));
      expect(out.proposal, isNull);
    });

    test('回执 text 与改动前逐字节一致（锁模型面零变化）', () async {
      final out = await proposeCleanup({
        'photo_ids': ['p1', 'p2'],
        'reason': '近重复组',
      }, deps);

      // 回执 text 不含保留建议信息（仅 UI 可见）
      expect(out.text, isNot(contains('保留')));
      expect(out.text, isNot(contains('建议')));
      // 回执 text 与改动前逐字节一致
      expect(
        out.text,
        '已生成清理提案：2 张。\n理由：近重复组\n等待用户在确认卡上确认（执行软删，本轮可撤销）。',
      );
      // 但 proposal 内有 keep 数据
      expect(out.proposal!.keepIds, isNotEmpty);
      expect(out.proposal!.metadataPreview, isNotEmpty);
    });
  });
}
