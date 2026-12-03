/// 写操作两阶段（spec §2）：organize 直接执行（可逆）；
/// propose_cleanup 只产提案（确认卡在 UI 层执行软删）。
library;

import 'agent_tools.dart';
import 'tool_impl_view.dart' show fenceUntrusted;
import '../../core/db/cluster_dao.dart';
import '../../domain/photo_meta.dart';

int _proposalCounter = 0;

/// 提案卡唯一 id：时间戳36进制-后缀（organize 传自增计数，people 传动作名）。
String newProposalId(String suffix) =>
    '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-$suffix';

/// B1-8：日期未完整生效时清理提案侧硬门——回执只说范围可能不对、本轮
/// 不出卡，并引导用自然语言确认时间范围；不以「校验错误」开头（日期不
/// 是用户填错），不回显任何原值。
const String kDateGateProposalText =
    '本轮有日期没能识别，检索没有按完整的日期范围筛选，清理范围可能不对：'
    '这一轮不出清理提案。请先用一句话和用户确认时间范围（自然语言即可），'
    '日期认出来后再出提案。';

const _actions = [
  'create_album', 'add_to_album', 'remove_from_album', 'delete_album',
  'rename_cluster', 'merge_clusters', 'add_tags', 'remove_tags', 'move_photo',
];

const int _nameMax = 100; // A16：相册名/簇名/相册寻址名长度上限
const int _reasonMax = 500; // A16：清理理由长度上限
const int _tagMax = 50; // #181：单标签长度上限（标签会入库并回显）
const int _tagsMax = 100; // #181/#370：标签条数上限（remove_tags 绑定变量天花板）

final List<AgentToolDef> favoriteTools = [
  AgentToolDef(
    'set_favorite',
    '收藏或取消收藏照片。用户说「收藏这张」「把这几张加入收藏」时调。',
    {
      'type': 'object',
      'properties': {
        'photo_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          // #179（对抗审查 F-2）：三个 photo_ids 口里此处唯一缺上限，
          // 与 organize/propose_cleanup 的 999 对齐（回执回显随输入有界）。
          'maxItems': 999,
        },
        'favorite': {
          'type': 'boolean',
          'description': 'true=收藏，false=取消收藏，默认 true',
        },
      },
      'required': ['photo_ids'],
    },
    setFavorite,
    statusLabel: '收藏',
    risk: ToolRisk.mutate,
  ),
];

/// A16 写路字符串护栏：非字符串/清洗后为空/超长 → 左值为给模型的校验
/// 错误文案；通过 → 右值为清洗结果（去控制字符含换行、trim）。
/// （#180 对抗审查：换行曾整段放行，模型可借 reason/name 在确认卡上
/// 伪造行式系统文本——换行一并剥掉，理由/名称一律单行。）
(String, String?) _guardStr(Object? raw, String field, int maxLen) {
  if (raw is! String) return ('校验错误：$field 必须是字符串', null);
  final clean = String.fromCharCodes(
      raw.runes.where((r) => r >= 0x20 && r != 0x7F));
  final t = clean.trim();
  if (t.isEmpty) return ('校验错误：$field 不能为空', null);
  if (t.length > maxLen) {
    return ('校验错误：$field 过长（${t.length} 字，上限 $maxLen）', null);
  }
  return ('', t);
}

/// 批次一挂账①：photo_ids/tags/source_cluster_ids 非数组给校验错误
/// （FormatException 由调用处 catch 转 ToolOutcome），不再 TypeError
/// 穿成「工具执行失败」英文栈。
List<String> _stringList(Object? raw, String field) {
  if (raw == null) return const [];
  if (raw is! List) throw FormatException('$field 必须是字符串数组');
  // #369（对抗审查 NEW-3）：非字符串元素静默丢弃=部分写不报错，模型还
  // 以为全量生效——与上行非数组处理同口径，显式抛校验错误。
  return [
    for (final e in raw)
      e is String ? e : throw FormatException('$field 含非字符串元素'),
  ];
}

final List<AgentToolDef> organizeAndProposeTools = [
  AgentToolDef(
    'organize',
    '整理写操作：建相册/相册加图/移出相册/删相册/簇改名/簇合并/加用户标签/去用户标签/单图换簇。移出相册与删除相册只出确认卡不直接执行（移出可撤销；删相册不可恢复、照片本体不受影响）。软删照片不在本工具——只能走 propose_cleanup。',
    {
      'type': 'object',
      'properties': {
        'action': {'type': 'string', 'enum': _actions},
        'name': {'type': 'string', 'description': '相册名或新簇名'},
        'album': {
          'type': 'string',
          'description': '相册名（add_to_album/remove_from_album/delete_album）',
        },
        'photo_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 999,
        },
        // #181（对抗审查 NEW-1）：tags 曾零清洗零上限——控制字符/换行/
        // 超长文本原样入库并回显。schema 与 handler 双口封顶。
        'tags': {'type': 'array', 'items': {'type': 'string'}, 'maxItems': _tagsMax},
        'cluster_id': {'type': 'string', 'description': '目标簇编号（如 c0012），不是簇名'},
        'source_cluster_ids': {'type': 'array', 'items': {'type': 'string'}, 'description': '源簇编号列表'},
        'target_cluster_id': {'type': 'string', 'description': '目标簇编号'},
        'photo_id': {'type': 'string', 'description': 'move_photo：单图 id'},
      },
      'required': ['action'],
    },
    organize,
    statusLabel: '整理',
    risk: ToolRisk.mutate,
  ),
  AgentToolDef(
    'propose_cleanup',
    '生成清理提案（绝不直接删除）。photo_ids 须来自 find_duplicates 等工具的结果，理由写清为什么可删。用户确认后才软删，可撤销。',
    {
      'type': 'object',
      'properties': {
        'photo_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 999,
        },
        'reason': {'type': 'string', 'description': '清理理由（给用户看）'},
      },
      'required': ['photo_ids', 'reason'],
    },
    proposeCleanup,
    statusLabel: '拟清理提案',
    risk: ToolRisk.cleanup,
  ),
];

const String _guardBlockText =
    '校验错误：本轮该动作已因参数校验被拒，禁止改参重试；'
    '请如实向用户说明被拒原因，未执行任何操作';

Future<ToolOutcome> organize(Map<String, dynamic> a, ToolDeps deps) async {
  final action = a['action'] as String?;
  if (action != null && deps.turnGuard.rejectedActions.contains(action)) {
    return const ToolOutcome(_guardBlockText);
  }
  final out = await _organizeImpl(a, deps);
  if (out.text.startsWith('校验错误')) {
    if (action != null) deps.turnGuard.rejectedActions.add(action);
  }
  return out;
}

Future<ToolOutcome> _organizeImpl(Map<String, dynamic> a, ToolDeps deps) async {
  final action = a['action'] as String?;
  if (action == null || !_actions.contains(action)) {
    return ToolOutcome('校验错误：action 必须是 ${_actions.join('/')} 之一');
  }
  final db = deps.db;
  try {
    final rawIdCount = _stringList(a['photo_ids'], 'photo_ids').length;
    if (rawIdCount > 999) {
      return ToolOutcome(
          '校验错误：单次照片数过多（当前 $rawIdCount，上限 999），请分批处理');
    }
    List<String> findMissing(List<String> ids) {
      final known = db.photoMeta.existingIds(ids); // A14② 点查替全表
      return [for (final id in ids) if (!known.contains(id)) id];
    }

    switch (action) {
      case 'create_album':
        final (nameErr, name) = _guardStr(a['name'], 'name', _nameMax);
        if (name == null) return ToolOutcome(nameErr);
        if (db.userAlbum.albumIdByName(name) != null) {
          return ToolOutcome('校验错误：相册「$name」已存在');
        }
        // B3-4：先校验全部 photo_ids 再落库——坏 id 早退零相册行，
        // 相册页不再莫名多出空册；空 ids 仍允许只建空册。
        final ids = _stringList(a['photo_ids'], 'photo_ids');
        final bad = ids.isEmpty ? const <String>[] : findMissing(ids);
        if (bad.isNotEmpty) return _badIds(bad);
        final id = db.userAlbum.createAlbum(name);
        if (ids.isNotEmpty) {
          db.userAlbum.addToAlbum(id, ids);
        }
        deps.onLibraryWrite?.call(); // R2-6：建册（含随建加图）即时刷新
        // B1-3：空库建空册如实披露；有照片或随建加图时原文不变。
        if (ids.isEmpty && db.photoMeta.count() == 0) {
          return ToolOutcome('已建空相册「$name」；库里还没有照片，扫描入库后再添加。');
        }
        return ToolOutcome('已建相册「$name」'
            '${ids.isEmpty ? '' : '（${ids.length} 张）'}，可在相册页查看。');
      case 'add_to_album':
        final (albumErr, album) = _guardStr(a['album'], 'album', _nameMax);
        if (album == null) return ToolOutcome(albumErr);
        final id = db.userAlbum.albumIdByName(album);
        if (id == null) {
          return ToolOutcome('校验错误：相册「$album」不存在（可先 create_album）');
        }
        final ids = _stringList(a['photo_ids'], 'photo_ids');
        if (ids.isEmpty) return const ToolOutcome('校验错误：photo_ids 为空');
        final bad = findMissing(ids);
        if (bad.isNotEmpty) return _badIds(bad);
        db.userAlbum.addToAlbum(id, ids);
        deps.onLibraryWrite?.call(); // R2-6：加图即时刷新
        return ToolOutcome('已向相册「$album」加入 ${ids.length} 张（现共 '
            '${db.userAlbum.albumPhotoIds(id).length} 张）');
      case 'remove_from_album':
        // B3 U2（D2）：出轻卡不直执——移出可撤销（撤销=re-add 成员行）。
        final (albumErr, album) = _guardStr(a['album'], 'album', _nameMax);
        if (album == null) return ToolOutcome(albumErr);
        final albumId = db.userAlbum.albumIdByName(album);
        if (albumId == null) {
          return ToolOutcome('校验错误：相册「$album」不存在（可先 create_album）');
        }
        final rmIds = _stringList(a['photo_ids'], 'photo_ids').toSet().toList();
        if (rmIds.isEmpty) return const ToolOutcome('校验错误：photo_ids 为空');
        final members = db.userAlbum.albumPhotoIds(albumId).toSet();
        final notIn = [for (final x in rmIds) if (!members.contains(x)) x];
        if (notIn.isNotEmpty) {
          return ToolOutcome(
              '校验错误：以下照片不在相册「$album」里：${notIn.join(', ')}');
        }
        return ToolOutcome('已生成整理提案卡，等待用户确认移出',
            organizeProposal: OrganizeProposal(
                id: newProposalId('${++_proposalCounter}'),
                action: 'remove_from_album',
                summary: '将把 ${rmIds.length} 张照片移出相册「$album」。'
                    '移出后照片仍保留在相册库，可撤销。',
                targetName: album,
                splitPhotoIds: rmIds,
                albumId: albumId,
                anchorMemberIds: [...rmIds]..sort()));
      case 'delete_album':
        // B3 U2（D4）：出强卡不直执——相册行删后不可恢复；成员快照
        // 进 splitPhotoIds 供重建（agent 可再走 create_album+add_to_album）。
        final (albumErr, album) = _guardStr(a['album'], 'album', _nameMax);
        if (album == null) return ToolOutcome(albumErr);
        final delId = db.userAlbum.albumIdByName(album);
        if (delId == null) {
          return ToolOutcome('校验错误：相册「$album」不存在');
        }
        final memberIds = db.userAlbum.albumPhotoIds(delId);
        return ToolOutcome('已生成整理提案卡，等待用户确认删除相册',
            organizeProposal: OrganizeProposal(
                id: newProposalId('${++_proposalCounter}'),
                action: 'delete_album',
                summary: '将删除相册「$album」（成员 ${memberIds.length} 张）。'
                    '相册本身不可恢复，只能新建；重新加图的顺序会变。'
                    '照片本体不受影响。本操作没有撤销按钮。',
                targetName: album,
                splitPhotoIds: memberIds,
                albumId: delId,
                anchorMemberIds: [...memberIds]..sort()));
      case 'rename_cluster':
        final cid = a['cluster_id'] as String?;
        final (nameErr, name) = _guardStr(a['name'], 'name', _nameMax);
        // 终审 MINOR①：nameErr 须透传——笼统「必填」会让模型对超长名重试打转。
        if (cid == null) return const ToolOutcome('校验错误：cluster_id 必填');
        if (name == null) return ToolOutcome(nameErr);
        if (!db.clusterDao.listAll().any((c) => c.clusterId == cid)) {
          return ToolOutcome(_clusterNotFoundWithCandidates(cid, db.clusterDao));
        }
        final old = db.clusterDao.nameOf(cid);
        final count = db.clusterDao.liveMemberCount(cid);
        // B1-3：零成员分类出卡只会让用户整理不存在的对象——如实回退。
        if (count == 0) {
          return const ToolOutcome('该分类还没有照片，扫描完成后再整理');
        }
        return ToolOutcome('已生成整理提案卡，等待用户确认改名',
            organizeProposal: OrganizeProposal(
                id: newProposalId('${++_proposalCounter}'),
                action: 'rename',
                summary: '将把簇「${old ?? '（无名）'}」改名为「$name」（成员 $count 张）。改名可撤销。',
                targetCid: cid,
                targetName: old,
                oldName: old,
                oldNameSrc: db.clusterDao.nameSrcOf(cid),
                newName: name,
                anchorMemberIds: db.clusterDao
                    .liveClusterMembers()
                    .where((m) => m.clusterId == cid)
                    .map((m) => m.photoId)
                    .toList()
                  ..sort()));
      case 'merge_clusters':
        // #183（data-opus F4）：重复源 id 会让 srcNames/计数翻倍并持久进
        // 提案卡——去重保序（LinkedHashSet 首现位次）。
        final srcs =
            _stringList(a['source_cluster_ids'], 'source_cluster_ids')
                .toSet()
                .toList();
        final target = a['target_cluster_id'] as String?;
        if (srcs.isEmpty || target == null) {
          return const ToolOutcome(
              '校验错误：source_cluster_ids 与 target_cluster_id 必填');
        }
        final allClusters = db.clusterDao.listAll();
        final known = {for (final c in allClusters) c.clusterId};
        for (final s in [...srcs, target]) {
          if (!known.contains(s)) return ToolOutcome(_clusterNotFoundWithCandidates(s, db.clusterDao));
        }
        if (srcs.contains(target)) {
          return const ToolOutcome(
              '校验错误：target_cluster_id 不能出现在 source_cluster_ids 里（自合并无意义）');
        }
        // 缺陷⑨：合并前抓取源簇真名（合并后源簇行已删，事后取不到）
        final nameById = {for (final c in allClusters) c.clusterId: c.name};
        final srcNames = [
          for (final s in srcs) (s, db.clusterDao.nameOf(s) ?? '（无名）'),
        ];
        final targetName = nameById[target] ?? '（无名）';
        final targetCount = db.clusterDao.liveMemberCount(target);
        final total = targetCount +
            srcNames.fold(0, (a, s) => a + db.clusterDao.liveMemberCount(s.$1));
        // B1-3：零总成员合并出卡同样无对象可整理——如实回退。
        if (total == 0) {
          return const ToolOutcome('该分类还没有照片，扫描完成后再整理');
        }
        return ToolOutcome('已生成整理提案卡，等待用户确认合并',
            organizeProposal: OrganizeProposal(
                id: newProposalId('${++_proposalCounter}'),
                action: 'merge',
                summary: '将把 ${srcNames.map((s) => '「${s.$2}」').join('、')} '
                    '合并入「$targetName」（现 $targetCount 张，合并后约 $total 张）。'
                    '合并后不可撤销。',
                targetCid: target,
                targetName: targetName,
                sources: srcNames,
                anchorMemberIds: db.clusterDao
                    .liveClusterMembers()
                    .where((m) => [target, ...srcNames.map((s) => s.$1)].contains(m.clusterId))
                    .map((m) => m.photoId)
                    .toList()
                  ..sort()));
      case 'add_tags':
      case 'remove_tags':
        final ids = _stringList(a['photo_ids'], 'photo_ids');
        final rawTags = _stringList(a['tags'], 'tags');
        if (rawTags.length > _tagsMax) {
          return ToolOutcome(
              '校验错误：标签过多（当前 ${rawTags.length}，上限 $_tagsMax）');
        }
        // #181：逐元素去控制字符（含换行，防伪造行式文本）+ trim + 长度上限。
        final tags = [
          for (final t in rawTags)
            String.fromCharCodes(t.runes.where((r) => r >= 0x20 && r != 0x7F))
                .trim(),
        ].where((t) => t.isNotEmpty).toList();
        for (final t in tags) {
          if (t.length > _tagMax) {
            return ToolOutcome(
                '校验错误：单个标签过长（${t.length} 字，上限 $_tagMax）');
          }
        }
        if (ids.isEmpty || tags.isEmpty) {
          return const ToolOutcome('校验错误：photo_ids 与 tags 必填');
        }
        // #370（data-haiku F6）：remove_tags 是单条 DELETE，绑定变量 =
        // ids+tags 合计，超 999 会撞 SQLite 变量天花板炸成「工具执行失败」。
        if (action == 'remove_tags' && ids.length + tags.length > 999) {
          return const ToolOutcome('校验错误：照片数与标签数合计过多，请分批处理');
        }
        final bad = findMissing(ids);
        if (bad.isNotEmpty) return _badIds(bad);
        if (action == 'add_tags') {
          db.userAlbum.addTags(ids, tags);
        } else {
          db.userAlbum.removeTags(ids, tags);
        }
        return ToolOutcome('已${action == 'add_tags' ? '加' : '移除'}标签 '
            '${tags.join(',')}（${ids.length} 张）');
      case 'move_photo':
        final pid = a['photo_id'] as String?;
        final targetCid = a['target_cluster_id'] as String?;
        if (pid == null || targetCid == null) {
          return const ToolOutcome('校验错误：photo_id 与 target_cluster_id 必填');
        }
        // 照片存在性
        final known = db.photoMeta.existingIds([pid]);
        if (!known.contains(pid)) {
          return ToolOutcome('校验错误：照片 $pid 不存在');
        }
        // 目标簇存在性
        if (!db.clusterDao.listAll().any((c) => c.clusterId == targetCid)) {
          return ToolOutcome(_clusterNotFoundWithCandidates(targetCid, db.clusterDao));
        }
        // 执行换簇
        final oldCid = db.clusterDao.reassignPhoto(pid, targetCid);
        if (oldCid == null) {
          return ToolOutcome('校验错误：照片 $pid 当前无所属簇，无法移动');
        }
        final oldName = db.clusterDao.nameOf(oldCid) ?? '（无名）';
        final newName = db.clusterDao.nameOf(targetCid) ?? '（无名）';
        deps.onLibraryWrite?.call(); // R2-6：换簇即时刷新分类页
        return ToolOutcome('已将照片从「$oldName」移至「$newName」',
            showPhotoIds: [pid]);
    }
  } on FormatException catch (e) {
    return ToolOutcome('校验错误：${e.message}');
  }
  return const ToolOutcome('校验错误：未知 action');
}

/// T3 候选回执是模型可见的不可信文本出口：原值进入错误行前复用写路
/// 同一套护栏（去控制字符+trim+长度上限），并加围栏标记，防伪造权威行。
String _clusterNotFoundWithCandidates(Object? raw, ClusterDao clusterDao) {
  final (err, cleaned) = _guardStr(raw, 'cluster_id', _nameMax);
  if (cleaned == null) return err;
  final allClusters = clusterDao.listAll();
  final matchingIds = <String>[];
  for (final c in allClusters) {
    if (c.name == cleaned) {
      matchingIds.add(c.clusterId);
      if (matchingIds.length >= 5) break; // 最多 5 个候选
    }
  }
  final echo = fenceUntrusted(cleaned, _nameMax);
  if (matchingIds.isNotEmpty) {
    final candidates = matchingIds.join(', ');
    return '校验错误：簇 $echo 不存在（同名簇编号：$candidates，请从下列编号选一个）';
  }
  return '校验错误：簇 $echo 不存在';
}

ToolOutcome _badIds(List<String> missing) =>
    ToolOutcome('校验错误：以下 photo_id 不存在：${missing.join(', ')}（禁止编造 id）');

Future<ToolOutcome> proposeCleanup(Map<String, dynamic> a, ToolDeps deps) async {
  try {
    // 批次四挂账①：模型输出重复 id 时复核网格「已选 X/Y 张」与全选切换
    // 被破坏——去重保序（LinkedHashSet 首现位次）。
    final ids = _stringList(a['photo_ids'], 'photo_ids').toSet().toList();
    final (reasonErr, reason) = _guardStr(a['reason'], 'reason', _reasonMax);
    if (ids.isEmpty) {
      return const ToolOutcome('校验错误：photo_ids 必填');
    }
    if (reason == null) {
      return ToolOutcome(reasonErr);
    }
    if (ids.length > 999) {
      return ToolOutcome(
          '校验错误：单次照片数过多（当前 ${ids.length}，上限 999），请分批处理');
    }
    // B2-1：空库硬门——零活照片时拼 id 也不能出清理提案。
    if (deps.db.photoMeta.count() == 0) {
      return const ToolOutcome(
          '校验错误：库内还没有照片，请先到相册页扫描入库（或等待扫描完成），不能生成清理提案。');
    }
    // B2-1：候选硬门——有本轮候选快照时目标必须来自检索定位，
    // 防零命中被模型硬凑 id 变成删除卡。roundCandidateIds==null 旧调用原行为。
    final roundCandidates = deps.roundCandidateIds;
    if (roundCandidates != null &&
        ids.every((id) => !roundCandidates.contains(id))) {
      return const ToolOutcome(
          '校验错误：这批照片不在本轮检索候选里，请先用 find_duplicates / query_photos 定位，再按候选出清理提案。');
    }
    final known = deps.db.photoMeta.existingIds(ids); // A14② 点查替全表
    final missing = [for (final id in ids) if (!known.contains(id)) id];
    if (missing.isNotEmpty) return _badIds(missing);
    // B1-8：日期未完整生效时不出清理提案——参数/编号/空库/候选等既有
    // 校验均排在它之前；本轮其余工具照常，模型换可识别日期重检后自然恢复。
    if (deps.roundDateDropped) {
      return const ToolOutcome(kDateGateProposalText);
    }
    // T5 B2 批：收集 PhotoMeta 生成保留建议（零执行路径改变，仅填充 CleanupProposal 字段）
    final metas = <PhotoMeta>[];
    for (final id in ids) {
      final m = deps.db.photoMeta.findById(id);
      if (m != null) metas.add(m);
    }
    // S13：查重成员→keep 映射只读，取与当前评审成员相交的部分；
    // 不读 keep 的 PhotoMeta、不扩充 metas、不改 photoIds/selIds/卡面 N。
    final skipMap = deps.db.dedupMerge.loadSkipMap();
    final dedupKeepIds = <String, String>{
      for (final entry in skipMap.entries)
        if (known.contains(entry.key) && ids.contains(entry.value))
          entry.key: entry.value,
    };
    final review = buildKeepReview(metas, dedupKeepIds: dedupKeepIds);
    // 防御性截断：metadataPreview <= 120 字，keepReasons 每条 <= 20 字
    final preview = review.metadataPreview.length > 120
        ? review.metadataPreview.substring(0, 120)
        : review.metadataPreview;
    final reasons = <String, String>{
      for (final entry in review.keepReasons.entries)
        entry.key: entry.value.length > 20
            ? entry.value.substring(0, 20)
            : entry.value
    };
    return ToolOutcome(
      '已生成清理提案：${ids.length} 张。\n理由：$reason\n'
      '等待用户在确认卡上确认（执行软删，本轮可撤销）。',
      proposal: CleanupProposal(
        ids,
        reason,
        id: newProposalId('${++_proposalCounter}'),
        keepIds: review.keepIds,
        keepReasons: reasons,
        metadataPreview: preview,
      ));
  } on FormatException catch (e) {
    return ToolOutcome('校验错误：${e.message}');
  }
}

Future<ToolOutcome> setFavorite(Map<String, dynamic> a, ToolDeps deps) async {
  try {
    final ids = _stringList(a['photo_ids'], 'photo_ids');
    if (ids.isEmpty) {
      return const ToolOutcome('校验错误：photo_ids 为空');
    }
    // #179（对抗审查 F-2）：与 organize/propose_cleanup 同款 999 运行时口
    // （schema maxItems 只是引导，模型可越）。
    if (ids.length > 999) {
      return ToolOutcome(
          '校验错误：单次照片数过多（当前 ${ids.length}，上限 999），请分批处理');
    }
    final fav = a['favorite'] as bool? ?? true;
    // A4：三态分类——软删照片与幻觉 id 分开报告，不再混在「不存在」桶。
    final cls = deps.db.photoMeta.classifyIds(ids);
    // #185（data-haiku F3）：逐条 autocommit 改单条批量 UPDATE——中断不再
    // 留「前半已收藏后半没动」的持久半态。
    if (cls.live.isNotEmpty) {
      deps.db.photoMeta.setFavoriteBatch(cls.live, fav);
      deps.onLibraryWrite?.call(); // R2-6：收藏写库即时刷新
    }
    final verb = fav ? '收藏' : '取消收藏';
    final buf = StringBuffer('已$verb ${cls.live.length} 张');
    if (cls.deleted.isNotEmpty) {
      // #184（db-photometa D4）：deleted=1=回收站可恢复，deleted=2=永久墓碑，
      // 混称「已回收站」违反 receipt-honesty——分开表述。（域对象 deleted
      // 是 bool，1/2 区分走原始行读。）
      final delIds = cls.deleted.toList();
      final delRows = deps.db.db.select(
          'SELECT id, deleted FROM photo_meta WHERE id IN '
          '(${List.filled(delIds.length, '?').join(', ')})',
          delIds);
      final delById = {
        for (final r in delRows) r['id'] as String: r['deleted'] as int,
      };
      final recycled = <String>[];
      final tombstoned = <String>[];
      for (final id in delIds) {
        ((delById[id] ?? 0) == 2 ? tombstoned : recycled).add(id);
      }
      // B3-4：回执只报数量——被忽略的内部 id/文件名不回给模型，
      // 成功行「已收藏 N 张」口径不变。
      if (recycled.isNotEmpty) {
        buf.write('；回收站中已忽略 ${recycled.length} 张');
      }
      if (tombstoned.isNotEmpty) {
        buf.write('；已永久隐藏已忽略 ${tombstoned.length} 张');
      }
    }
    if (cls.missing.isNotEmpty) {
      buf.write('；不存在已忽略 ${cls.missing.length} 张');
    }
    return ToolOutcome(buf.toString());
  } on FormatException catch (e) {
    return ToolOutcome('校验错误：${e.message}');
  }
}
