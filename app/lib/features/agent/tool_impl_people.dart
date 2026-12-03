/// 人物工具（2026-10-18）：list_people / find_photos_by_person / name_person。
/// person 参数解析顺序：精确名字 → 未命名称呼「人物N」 → person id → id 前缀兜底。
library;

import 'dart:typed_data';

import '../../core/db/app_database.dart';
import '../../core/db/face_dao.dart';
import 'agent_tools.dart'
    show
        AgentToolDef,
        OrganizeProposal,
        ToolDeps,
        ToolOutcome,
        ToolRisk,
        personDisplayLabel,
        resolvePersonRef,
        sanitizeName;
import 'library_greeting.dart' show kEmptyLibraryScanHint;
import 'tool_impl_organize.dart' show newProposalId;

String personLabel(String id, String? name) => personDisplayLabel(id, name);

/// 「人物N」是系统称呼，不得落库成与别的未命名人物撞车的名字
/// （名字档优先于称呼档，撞车后那位未命名人物就无法再按称呼寻址）。
final _systemLabelPattern = RegExp(r'^人物\d+$');

/// B1-6：多位匹配每行附首图日期（按 exifTime 最早；无时间=「首图 无时间」）。
/// 日期只取年月日，不回显路径/文件名；四处「找到多位匹配」共用本函数。
String _listLines(List<(String id, String? name, int size)> people,
    {Map<String, DateTime?>? firstDates}) => [
      // K2：未命名人物只打称呼（人物N），不出 p 编号——人物 id 与照片 id
      // 同形、回复里禁出现 p 编号；称呼本身可作 person 参数寻址。已命名的
      // 仍带编号（编号 | 名字 | 照片数）。
      for (final (id, name, n) in people)
        '${(name ?? '').isEmpty ? personLabel(id, name) : '$id | ${sanitizeName(name!)}'}'
        ' | $n 张${firstDates == null ? '' : ' | 首图 ${_firstDay(firstDates[id])}'}',
    ].join('\n');

String _firstDay(DateTime? t) => t == null
    ? '无时间'
    : '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';

/// 每位人物最早拍摄时间（只按 exifTime；无时间的行不参与，落「无时间」）。
/// 零库零读取；一次 SQL 出端，禁止拼库内容字段。
Map<String, DateTime?> _firstDates(ToolDeps deps, Iterable<String> ids) {
  final set = ids.toSet();
  if (set.isEmpty) return const {};
  final placeholders = set.map((_) => '?').join(',');
  final rows = deps.db.db.select(
      'SELECT f.person_id AS pid, MIN(pm.exif_time) AS t '
      'FROM face f JOIN photo_meta pm ON f.photo_id = pm.id '
      'WHERE pm.deleted = 0 AND f.person_id IN ($placeholders) '
      'GROUP BY f.person_id', set.toList());
  return {
    for (final r in rows)
      r['pid'] as String: (r['t'] as int?) == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(r['t'] as int),
  };
}

List<(String, String?, int)> _livePeople(ToolDeps deps) =>
      // R2-8：展示口径=照片数（person.size 存的是脸数，九宫格证件照 9 脸
      // 只算 1 张）；花名册/回执/hint 全部随此单点变照片口径。
      // P5：一条 SQL 出名册（旧实现每位人物三条查询）。
      deps.db.faceDao.livePeopleLite();

/// #82（对抗审查 F2）：错误路径不回全量花名册（人物 id+名字+张数全量
/// 出端属过度披露），只给数量与下一步指引；点名列表仅「多位匹配」
/// 澄清按命中者返回。
String _rosterHint(List<(String, String?, int)> people) =>
    '当前共 ${people.length} 位人物，可用 list_people 查看称呼与名字。';

Future<ToolOutcome> _listPeople(
    Map<String, dynamic> a, ToolDeps deps) async {
  final people = _livePeople(deps);
  if (people.isEmpty) {
    return const ToolOutcome('还没有识别人物。$kEmptyLibraryScanHint');
  }
  return ToolOutcome('共 ${people.length} 位人物：\n${_listLines(people)}');
}

Future<ToolOutcome> _findByPerson(
    Map<String, dynamic> a, ToolDeps deps) async {
  final q = (a['person'] as String?)?.trim() ?? '';
  final people = _livePeople(deps);

  // 逗号分隔多人名（合影查询）
  final names = q.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  if (names.isEmpty) {
    return ToolOutcome('缺少 person 参数。${_rosterHint(people)}');
  }

  final pids = <String>{};
  final resolvedNames = <String>[];
  for (final name in names) {
    final resolved = resolvePersonRef(name, people);
    if (resolved.isEmpty) {
      return ToolOutcome('没找到人物「$name」。${_rosterHint(people)}');
    }
    if (resolved.length > 1) {
      final matches = people.where((e) => resolved.contains(e.$1)).toList();
      return ToolOutcome(
          '找到多位匹配「$name」：\n'
          '${_listLines(matches, firstDates: _firstDates(deps, resolved))}'
          '\n请用上面的称呼或编号指定其中一位。');
    }
    pids.add(resolved.first);
    resolvedNames.add(
        personLabel(resolved.first, people.firstWhere((e) => e.$1 == resolved.first).$2));
  }

  // #87（data-haiku N2）：多 token 指向同一人时 pids 折叠成 1 个，
  // photoIdsOfPersons 的单人捷径会返回整人相册当「合影」答案——显式
  // 澄清，不折叠。
  if (names.length > 1 && pids.length != names.length) {
    return ToolOutcome(
        '参数里有重复指向同一人物（${resolvedNames.map(sanitizeName).join('、')}），'
        '合影查询请给出两位不同人物。');
  }

  final ids = names.length == 1
      ? deps.db.faceDao.photoIdsOfPerson(pids.first).toList()
      : deps.db.faceDao.photoIdsOfPersons(pids).toList();

  if (ids.isEmpty && names.length > 1) {
    return ToolOutcome('${resolvedNames.map(sanitizeName).join('和')}没有同框合影；若只要其中任一人的照片，请分两次查询。');
  }

  // A5（2026-11-15）：按 exifTime 降序（最新在前——展示位只有前 9，
  // 升序会让用户只看到最旧的 9 张）；无拍摄时间恒末位（与 UI 未知时间
  // 垫底惯例同款）；同秒以 id 升序定序（确定性，可测试）。
  final exifOf = {
    for (final m in deps.db.photoMeta.listAll()) m.id: m.exifTime,
  };
  int byNewest(String a, String b) {
    final ta = exifOf[a];
    final tb = exifOf[b];
    if (ta == null && tb == null) return a.compareTo(b);
    if (ta == null) return 1;
    if (tb == null) return -1;
    final c = tb.compareTo(ta);
    return c != 0 ? c : a.compareTo(b);
  }

  ids.sort(byNewest);

  final show = ids.take(9).toList();
  final nameStr = resolvedNames.length == 1
      ? '人物「${sanitizeName(resolvedNames.first)}」'
      : resolvedNames.map(sanitizeName).join('和');
  // F4: candidate set = full result (uncapped); caps are display-only
  return ToolOutcome(
    '$nameStr共 ${ids.length} 张'
        '${ids.isEmpty ? '' : '，按时间从新到旧'}'
        '${ids.length > show.length ? '，显示前 ${show.length}' : ''}。',
    showPhotoIds: show,
    candidateIds: ids,
    candidateHitCount: ids.length,
  );
}

Future<ToolOutcome> _namePerson(
    Map<String, dynamic> a, ToolDeps deps) async {
  final q = (a['person'] as String?)?.trim() ?? '';
  final name = (a['name'] as String?)?.trim() ?? '';
  // S26（对抗审查，2026-11-10）：兄弟工具（:197 /:240）都有空参数守卫。
  // 空 person 会让 _resolvePerson 的模糊匹配恰在「库中只有一位人物」时
  // 静默命中，改名直落——绕过多匹配澄清路径。
  if (q.isEmpty) {
    return const ToolOutcome('请说明要命名哪一位人物（可用 list_people 查看）。');
  }
  if (name.isEmpty) {
    return const ToolOutcome('名字不能为空。');
  }
  // #40（对抗审查 F1）：名字是入库持久文本（花名册/确认卡多处回显），
  // 换行/控制字符会在行式花名册里伪造行——清洗+限长后再校验落库。
  final cleaned = String.fromCharCodes(
          (a['name'] as String).runes.where((r) => r >= 0x20 && r != 0x7F))
      .trim();
  if (cleaned.isEmpty) {
    return const ToolOutcome('名字不能为空。');
  }
  if (cleaned.length > 100) {
    return ToolOutcome('名字过长（${cleaned.length} 字，上限 100）。');
  }
  final people = _livePeople(deps);
  // #187（对抗审查 F3）：改名是立即写，不接受前缀模糊命中——唯一前缀
  // 匹配会绕过澄清直接落笔。只认精确名/编号；模糊目标请先 list_people。
  final pids = resolvePersonRef(q, people, allowPrefix: false);
  if (pids.isEmpty) {
    return ToolOutcome('没找到人物「$q」。${_rosterHint(people)}');
  }
  if (pids.length > 1) {
    final matches = people.where((e) => pids.contains(e.$1)).toList();
    return ToolOutcome(
        '找到多位匹配「$q」：\n'
        '${_listLines(matches, firstDates: _firstDates(deps, pids))}'
        '\n请用上面的称呼或名字指定其中一位。');
  }
  final pid = pids.first;
  // writes-12：称呼门后移收窄——只有与别人的自动称呼撞车才拒绝，
  // 用户明确要把 p0002 叫作「人物2」时名字档和称呼档都指向同一人，
  // 不破坏寻址。重名检查仍在其后。
  if (_systemLabelPattern.hasMatch(cleaned) &&
      cleaned != personLabel(pid, null)) {
    return const ToolOutcome('「人物N」已被别人占用，请换一个称呼。');
  }
  // 检查重名。#371（data-opus F3）：只查 livePersons 会漏掉无活照片的
  // 人物行（照片全软删时不在此列）——恢复照片后撞出同名两行，改对全量
  // person 行检查。
  final allPersons = deps.db.faceDao.listPersons();
  final existing = allPersons.where((e) => e.name == cleaned && e.id != pid).toList();
  if (existing.isNotEmpty) {
    // R2-8：existing 走 listPersons() 不经 _livePeople，照片口径单独改。
    return ToolOutcome(
        '已有同名人物「$cleaned」'
        '（${deps.db.faceDao.photoIdsOfPerson(existing.first.id).length} 张）。'
        '你可以换个名字，或稍后用合并功能把两人合在一起。');
  }
  deps.db.faceDao.setPersonName(pid, cleaned);
  deps.onLibraryWrite?.call(); // R2-6：命名写库即时刷新人物栏
  // 清理 agentMemory 征询键（library_greeting 写的 face_ask:<pid>）。
  deps.db.agentMemory.delete('face_ask:$pid');
  // #372（对抗审查 F5）：副作用如实披露——命名顺带清除该人物的征询记忆。
  final target = people.firstWhere((e) => e.$1 == pid);
  // K2：回执用称呼（未命名=「人物N」），不出 p 编号。
  return ToolOutcome(
      '已把「${personLabel(pid, target.$2)}」命名为「$cleaned」（共 ${target.$3} 张照片），'
      '并清除了该人物的命名征询记忆。之后可以用「$cleaned」直接检索。'
      '命名会立即写库，助手没有撤销按钮；叫错请再次命名纠正或用合并功能处理。');
}

Future<ToolOutcome> _mergePersons(
    Map<String, dynamic> a, ToolDeps deps) async {
  final qa = (a['person_a'] as String?)?.trim() ?? '';
  final qb = (a['person_b'] as String?)?.trim() ?? '';
  if (qa.isEmpty || qb.isEmpty) {
    return const ToolOutcome('校验错误：person_a 与 person_b 必填');
  }
  final people = _livePeople(deps);
  final resolvedA = resolvePersonRef(qa, people);
  final resolvedB = resolvePersonRef(qb, people);
  if (resolvedA.isEmpty) {
    return ToolOutcome('没找到人物「$qa」。${_rosterHint(people)}');
  }
  if (resolvedB.isEmpty) {
    return ToolOutcome('没找到人物「$qb」。${_rosterHint(people)}');
  }
  if (resolvedA.length > 1) {
    final matches = people.where((e) => resolvedA.contains(e.$1)).toList();
    return ToolOutcome(
        '找到多位匹配「$qa」：\n'
        '${_listLines(matches, firstDates: _firstDates(deps, resolvedA))}'
        '\n请用上面的称呼或编号指定其中一位。');
  }
  if (resolvedB.length > 1) {
    final matches = people.where((e) => resolvedB.contains(e.$1)).toList();
    return ToolOutcome(
        '找到多位匹配「$qb」：\n'
        '${_listLines(matches, firstDates: _firstDates(deps, resolvedB))}'
        '\n请用上面的称呼或编号指定其中一位。');
  }
  final pidA = resolvedA.single;
  final pidB = resolvedB.single;
  if (pidA == pidB) {
    return const ToolOutcome('校验错误：person_a 与 person_b 是同一人物，无需合并');
  }
  final nameA = personLabel(pidA, people.firstWhere((e) => e.$1 == pidA).$2);
  final nameB = personLabel(pidB, people.firstWhere((e) => e.$1 == pidB).$2);
  final sizeA = deps.db.faceDao.photoIdsOfPerson(pidA).length;
  final sizeB = deps.db.faceDao.photoIdsOfPerson(pidB).length;
  // #188（data-opus F4）：两人共享照片（合影）时 sizeA+sizeB 重复计数，
  // 提案卡面改用并集口径（sizeA+sizeB-合影交集）。
  final shared = deps.db.faceDao.photoIdsOfPersons({pidA, pidB}).length;
  final unionSize = sizeA + sizeB - shared;
  // keep = 规模大的；等大时字典序小的 id 存活（沿用 _centroidMergePass idiom）
  final keepId =
      (sizeA > sizeB || (sizeA == sizeB && pidA.compareTo(pidB) < 0))
          ? pidA
          : pidB;
  final dropId = keepId == pidA ? pidB : pidA;
  final keepName = keepId == pidA ? nameA : nameB;
  final dropName = keepId == pidA ? nameB : nameA;
  final liveIds = deps.db.photoMeta.existingIds([
    ...deps.db.faceDao.photoIdsOfPerson(keepId),
    ...deps.db.faceDao.photoIdsOfPerson(dropId),
  ]);
  List<String> memberPhotos(String pid) {
    final all = deps.db.faceDao.photoIdsOfPerson(pid).toList()..sort();
    return all.where(liveIds.contains).take(6).toList();
  }
  return ToolOutcome(
    '已生成整理提案卡，等待用户确认合并',
    organizeProposal: OrganizeProposal(
      id: newProposalId('merge-persons'),
      action: 'merge_persons',
      summary: '将把「$dropName」的所有脸合并入「$keepName」（合并后共 $unionSize 张）。合并后不可撤销。',
      targetPersonId: keepId,
      targetName: keepName,
      sources: [(dropId, dropName)],
      memberPhotoIds: memberPhotos(keepId),
      dropMemberPhotoIds: memberPhotos(dropId),
      anchorMemberIds: [
        ...deps.db.faceDao.photoIdsOfPerson(keepId),
        ...deps.db.faceDao.photoIdsOfPerson(dropId),
      ].toList()
        ..sort(),
    ),
  );
}

/// 确保「未分配」虚拟 person __unassigned__ 存在（lazy-create）。
/// 公共方法：UI 路径（member_grid_sheet）也调用。
void ensureUnassignedPerson(AppDatabase db) {
  final all = db.faceDao.listPersons();
  if (all.any((p) => p.id == '__unassigned__')) return;
  db.faceDao.insertPerson(PersonRow(
    id: '__unassigned__',
    name: null,
    centroid: Float32List(512), // ponytail: 零向量占位，无实际语义
    size: 0,
  ));
}

Future<ToolOutcome> _removePhotoFromPerson(
    Map<String, dynamic> a, ToolDeps deps) async {
  final q = (a['person'] as String?)?.trim() ?? '';
  final photoId = (a['photo_id'] as String?)?.trim() ?? '';
  if (q.isEmpty || photoId.isEmpty) {
    return const ToolOutcome('校验错误：person 与 photo_id 必填');
  }
  final people = _livePeople(deps);
  // #187（对抗审查 F3）：移出照片是立即写，同 name_person——不认前缀
  // 模糊命中，只认精确名/编号。
  final resolved = resolvePersonRef(q, people, allowPrefix: false);
  if (resolved.isEmpty) {
    return ToolOutcome('没找到人物「$q」。${_rosterHint(people)}');
  }
  if (resolved.length > 1) {
    final matches = people.where((e) => resolved.contains(e.$1)).toList();
    return ToolOutcome(
        '找到多位匹配「$q」：\n'
        '${_listLines(matches, firstDates: _firstDates(deps, resolved))}'
        '\n请用上面的称呼或编号指定其中一位。');
  }
  final pid = resolved.single;
  // 该照片的脸（属于该 person 的）
  final faces = deps.db.faceDao
      .facesOfPerson(pid)
      .where((f) => f.photoId == photoId)
      .toList();
  if (faces.isEmpty) {
    return const ToolOutcome('校验错误：该照片不在该人物中');
  }
  // #189（data-opus F1）：N 次挪脸 + 两次 size 回填包进一个事务——中断
  // 不再留「脸移了 size 没算」的持久半态。
  int newSize = 0;
  deps.db.db.execute('BEGIN');
  try {
    ensureUnassignedPerson(deps.db);
    // B3-2：用户显式移出=冻结该人物的自动归类；与移脸同事务，失败一并回滚。
    deps.db.faceDao.markPersonUserTouched(pid);
    for (final f in faces) {
      deps.db.faceDao.moveFaceToPerson(f.id, '__unassigned__');
    }
    // 重算双方 size（R2-8：person.size canonical=活照片上的脸数，与
    // repairPersons/mergePersons 同口径；回执展示仍用照片数，两类消费不混写）
    newSize = deps.db.faceDao.facesOfPerson(pid).length;
    deps.db.faceDao.updatePerson(pid, size: newSize);
    final unassignedSize =
        deps.db.faceDao.facesOfPerson('__unassigned__').length;
    deps.db.faceDao.updatePerson('__unassigned__', size: unassignedSize);
    deps.db.db.execute('COMMIT');
  } catch (e) {
    deps.db.db.execute('ROLLBACK');
    rethrow;
  }
  final personName = personLabel(pid, people.firstWhere((e) => e.$1 == pid).$2);
  return ToolOutcome(
    '已把该照片从「$personName」移出'
    '（现 ${deps.db.faceDao.photoIdsOfPerson(pid).length} 张）。被移出的照片归入「未分配」。'
    '（已冻结该人物的自动归类，后续扫描不会再把这些脸自动分回去）。',
    showPhotoIds: [photoId],
  );
}

Future<ToolOutcome> _splitPerson(
    Map<String, dynamic> a, ToolDeps deps) async {
  final q = (a['person'] as String?)?.trim() ?? '';
  // #190（data-opus F5）：重复 id 会让 splitSize 虚高、remainSize 算出负数
  // 进卡面——去重保序。
  final photoIds =
      (a['photo_ids'] as List?)?.whereType<String>().toSet().toList() ?? [];
  if (q.isEmpty || photoIds.isEmpty) {
    return const ToolOutcome('校验错误：person 与 photo_ids 必填');
  }
  final people = _livePeople(deps);
  final resolved = resolvePersonRef(q, people);
  if (resolved.isEmpty) {
    return ToolOutcome('没找到人物「$q」。${_rosterHint(people)}');
  }
  if (resolved.length > 1) {
    final matches = people.where((e) => resolved.contains(e.$1)).toList();
    return ToolOutcome(
        '找到多位匹配「$q」：\n'
        '${_listLines(matches, firstDates: _firstDates(deps, resolved))}'
        '\n请用上面的称呼或编号指定其中一位。');
  }
  final pid = resolved.single;
  final personName = personLabel(pid, people.firstWhere((e) => e.$1 == pid).$2);
  final livePhotos = deps.db.faceDao.photoIdsOfPerson(pid);
  final validIds = photoIds.where(livePhotos.contains).toList();
  if (validIds.isEmpty) {
    return ToolOutcome('校验错误：photo_ids 中无有效照片属于人物「$personName」');
  }
  final currentSize = livePhotos.length;
  final splitSize = validIds.length;
  final remainSize = currentSize - splitSize;
  // #190（data-opus F5）：全拆会留下 size=0 幽灵人物行（封面/质心悬空，
  // 且从 livePersons 消失后无工具可再寻址）——直接拒绝。
  if (remainSize <= 0) {
    return ToolOutcome(
        '校验错误：不能把人物「$personName」的全部照片都拆出（会留下空人物）。'
        '请保留至少一张，或改用合并功能。');
  }
  final splitSet = validIds.toSet();
  final retainedIds = livePhotos.where((id) => !splitSet.contains(id)).toList()
    ..sort();
  final splitIds = validIds.toList()..sort();
  final liveSplitIds = deps.db.photoMeta.existingIds(livePhotos.toList());
  return ToolOutcome(
    '已生成整理提案卡，等待用户确认拆分',
    organizeProposal: OrganizeProposal(
      id: newProposalId('split-person'),
      action: 'split_person',
      summary: '将把 $splitSize 张照片从「$personName」拆出为新人物（现 $currentSize 张，拆分后「$personName」剩 $remainSize 张，新人物 $splitSize 张）。同一照片下属于该人物的多张脸会一并拆出。拆分后不可撤销。',
      targetPersonId: pid,
      targetName: personName,
      splitPhotoIds: validIds,
      memberPhotoIds: retainedIds.where(liveSplitIds.contains).take(6).toList(),
      dropMemberPhotoIds: splitIds.where(liveSplitIds.contains).take(6).toList(),
      anchorMemberIds: [
        ...deps.db.faceDao.photoIdsOfPerson(pid),
      ].toList()
        ..sort(),
    ),
  );
}

final List<AgentToolDef> peopleTools = [
  AgentToolDef(
    'list_people',
    '列出相册识别出的人物。每行=称呼 | 照片数；已命名的称呼是名字并另带编号（编号 | 名字 | 照片数），未命名的称呼是「人物N」。回答「有哪些人」或为 name_person/find_photos_by_person 找目标时用，person 参数直接填称呼。',
    {'type': 'object', 'properties': {}},
    _listPeople,
    statusLabel: '查看人物',
    risk: ToolRisk.read,
  ),
  AgentToolDef(
    'find_photos_by_person',
    '按人物找照片。person=人物名字（如「妈妈」）或未命名称呼（如「人物2」），多人合影用逗号分隔（如「妈妈,爸爸」）：逗号=同时出现的合影（取同框交集）；重名请先用 list_people 的称呼消歧。返回缩略图与完整候选。',
    {
      'type': 'object',
      'properties': {
        'person': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
      },
      'required': ['person'],
    },
    _findByPerson,
    statusLabel: '找这个人的照片',
    risk: ToolRisk.read,
  ),
  AgentToolDef(
    'name_person',
    '给人物命名（用户说「这是小明」「她是我妈妈」时用）。person=名字、称呼或编号，name=新名字。命名立即生效，之后可用名字检索。',
    {
      'type': 'object',
      'properties': {
        'person': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
        'name': {'type': 'string', 'description': '新名字'},
      },
      'required': ['person', 'name'],
    },
    _namePerson,
    statusLabel: '命名人物',
    risk: ToolRisk.mutate,
  ),
  AgentToolDef(
    'merge_persons',
    '合并两个人物为一个（用户说「把这两位合并」「这是同一个人」时用）。person_a/person_b=名字、称呼或编号。合并后不可撤销，出确认卡。结果中的编号只用于工具参数，转述用户时去掉编号只说名字。',
    {
      'type': 'object',
      'properties': {
        'person_a': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
        'person_b': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
      },
      'required': ['person_a', 'person_b'],
    },
    _mergePersons,
    statusLabel: '合并人物',
    risk: ToolRisk.mutate,
  ),
  AgentToolDef(
    'remove_photo_from_person',
    '把某张照片从人物中移出（用户说「这张不是 TA」「这张混进来了」时用）。person=名字、称呼或编号，photo_id=照片编号。直接执行（可逆：再挪回去即可）。结果中的编号只用于工具参数，转述用户时去掉编号只说名字。',
    {
      'type': 'object',
      'properties': {
        'person': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
        'photo_id': {'type': 'string', 'description': '照片编号'},
      },
      'required': ['person', 'photo_id'],
    },
    _removePhotoFromPerson,
    statusLabel: '移出照片',
    risk: ToolRisk.mutate,
  ),
  AgentToolDef(
    'split_person',
    '把某人物中的部分照片拆出新人物（用户说「这几张不是 TA」「把这几张拆出去」时用）。person=名字、称呼或编号，photo_ids=照片编号数组。出确认卡（不可撤）。结果中的编号只用于工具参数，转述用户时去掉编号只说名字。',
    {
      'type': 'object',
      'properties': {
        'person': {'type': 'string', 'description': '人物名字、称呼（人物N）或编号'},
        'photo_ids': {'type': 'array', 'items': {'type': 'string'}},
      },
      'required': ['person', 'photo_ids'],
    },
    _splitPerson,
    statusLabel: '拆分人物',
    risk: ToolRisk.mutate,
  ),
];
