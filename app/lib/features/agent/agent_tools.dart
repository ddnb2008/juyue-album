/// agent 工具层框架（M6 spec §3.3）：定义/注册/结果协议。
library;

import 'dart:typed_data';

import '../../core/db/app_database.dart';
import '../../domain/photo_meta.dart';
import '../local_mode/active_mode.dart';
import '../search/time_query.dart' show TimeWindow;
import '../search/search_service.dart' show SearchResult;
import 'tool_impl_query.dart' show queryAndOverviewTools;
import 'tool_impl_search.dart' show searchAndDupToolsForMode;
import 'tool_impl_view.dart' show viewAndDetailTools;
import 'tool_impl_organize.dart' show organizeAndProposeTools, favoriteTools;
import 'tool_impl_people.dart' show peopleTools;
import 'tool_impl_events.dart' show eventAndMemoryTools;
import 'tool_impl_similar.dart' show similarTools;
import 'tool_share.dart' show sharePhotosTools;
import 'tool_suggest.dart' show suggestActionTools;

/// B3-1：人物称呼与 person 参数解析单点真源。人物工具与 query_photos 都
/// 走这里，称呼档不再两套口径；零网络零 DB，可安全放在共用层。
final _pidPattern = RegExp(r'^p(\d{4,})$');

String personDisplayLabel(String id, String? name) {
  final n = name?.trim();
  if (n != null && n.isNotEmpty) return n;
  final m = _pidPattern.firstMatch(id);
  return m == null ? '未命名' : '人物${int.parse(m[1]!)}';
}

/// 解析顺序：精确名字 → 未命名称呼（人物N） → 精确 id → id 前缀匹配
/// （allowPrefix=false 时跳过前缀模糊，立即写工具专用，见 #187）。
List<String> resolvePersonRef(
    String q, List<(String id, String? name, int size)> people,
    {bool allowPrefix = true}) {
  final s = q.trim();
  final nameHits = [for (final (id, name, _) in people) if (name == s) id];
  final idHits = [for (final (id, _, _) in people) if (id == s) id];
  // #186（data-opus F2）：名字与他人编号同串时双双命中，两行从此互相
  // 卡在多匹配里永久失址——精确编号命中唯一时优先返回（敲的就是编号）。
  if (idHits.length == 1 && nameHits.isNotEmpty) return idHits;
  if (nameHits.isNotEmpty) return nameHits;
  // K2：称呼档只对未命名行生效——已被叫作「人物N」的真名走上面的名字档。
  final labelHits = [
    for (final (id, name, _) in people)
      if ((name ?? '').isEmpty && personDisplayLabel(id, name) == s) id,
  ];
  if (labelHits.isNotEmpty) return labelHits;
  if (idHits.isNotEmpty) return idHits;
  if (!allowPrefix) return const [];
  // 前缀匹配（如用户输入 'p000' 匹配 p0001, p0002...）
  return [for (final (id, _, _) in people) if (id.startsWith(s)) id];
}

/// B3-1：人物花名册行格式单点。未命名行只出称呼与张数、不泄漏 p 编号；
/// 已命名行保留 id 供同名人精确寻址（工具结果合法，用户回复仍禁编号）。
String personRosterLabelLines(List<(String id, String? name, int size)> people,
    {int cap = 20, bool withSize = true}) => [
      for (final (id, name, n) in people.take(cap))
        '${name == null || name.trim().isEmpty ? personDisplayLabel(id, name) : id}'
        ' | ${name == null || name.trim().isEmpty ? '未命名' : sanitizeName(name)}'
            '${withSize ? ' | $n 张' : ''}',
    ].join('\n');

/// 工具风险等级（T1 B2 批）：read=只读/出卡；cleanup=propose_cleanup；mutate=写库/命名/合并/拆分。
enum ToolRisk {
  read, // 查询/展示/详情/人物列举/事件/记忆/分享提案/建议/收藏/整理提案等只读或仅出卡
  cleanup, // propose_cleanup（仅出卡，不直接执行）
  mutate, // organize/set_favorite/name_person/merge_persons/remove_photo_from_person/split_person（写库）
}

/// 工具审计结果（T1 B2 批）：结构化枚举，禁止回执文本/库内容字段。
enum ToolAuditOutcome {
  ok, // 成功
  validationError, // 校验错误（out.text 以「校验错误」开头）
  toolError, // 工具执行异常
  proposal, // 产出提案（out.proposal != null）
  unknownTool, // def==null
  badArgs, // 非法 JSON 参数
  timeout, // 工具超时
  budgetRefused, // 单轮预算拒绝（安全批次 2 S1，handler 未执行）
}

/// 工具审计事件（T1 B2 批）：不可变类，字段=工具名/风险档/耗时/结果。
class ToolAuditEvent {
  const ToolAuditEvent({
    required this.tool,
    required this.risk,
    required this.startedAt,
    required this.durationMs,
    required this.outcome,
    this.toolName, // unknown_tool 时填 tc.name
  });
  final String tool; // 工具名（unknown_tool 时=toolName）
  final ToolRisk risk;
  final DateTime startedAt;
  final int durationMs;
  final ToolAuditOutcome outcome;
  final String? toolName; // 仅 unknown_tool 用
}

/// 工具执行结果协议（spec §3.3 统一返回）：紧凑文本 + 可选附图/提案。
class ToolOutcome {

  const ToolOutcome(this.text,
      {this.attachPhotoIds = const [],
      this.showPhotoIds = const [],
      this.candidateIds,
      this.inspectedTextIds = const [],
      this.candidateHitCount,
      this.candidateCapped = false,
      this.proposal,
      this.organizeProposal,
      this.shareProposal,
      this.suggestAction,
      this.dateFilterDropped = false});
  final String text;

  /// B1-8：日期参数认不出时检索照常，但仍把「本轮日期未完整生效」传给
  /// loop 落用户可见系统行，并在清理提案侧拦截。只报事实不回显原值。
  final bool dateFilterDropped;

  /// view_photos：loop 据此把 512 缩略图注入下一条消息（智谱 tool
  /// 消息只收纯文本，spec §2 看图机制）。
  final List<String> attachPhotoIds;

  /// show_photos：loop 发 LoopViewed 给 UI 展示；未查看的 shown ids
  /// 会经 attach 通道注入模型上下文（show 即 view，展示即查看）。
  final List<String> showPhotoIds;

  /// 候选照片 id 列表（query_photos / find_duplicates 填充，loop 读取用于进度提示）。
  /// null = 该工具不产生候选列表（如 view_photos / get_photo_details）。
  final List<String>? candidateIds;

  /// get_photo_details：实际读到文字详情的照片 id（存在且未软删才计入）。
  /// 未提供/缺失/失败 id 不计入，避免空读冒充已检视。
  final List<String> inspectedTextIds;

  /// 候选产出的命中总数（截断前）与是否触顶：loop 据此生成元数据清单
  /// 与覆盖行。null=本 outcome 未声明命中数（退化为 candidateIds.length）。
  final int? candidateHitCount;
  final bool candidateCapped;

  /// propose_cleanup：确认卡数据（本工具绝不直接执行删除）。
  final CleanupProposal? proposal;

  /// organize 分级确认：merge/rename 提案（Top4）。
  final OrganizeProposal? organizeProposal;

  /// share_photos：分享确认卡数据（本工具绝不直接发送，B3 U1）。
  final ShareProposal? shareProposal;

  /// suggest_action（T10）：后续动作建议数据（纯展示型，不落库不出卡）。
  final SuggestAction? suggestAction;
}

class CleanupProposal {
  const CleanupProposal(
    this.photoIds,
    this.reason, {
    this.id = '',
    this.keepIds = const [],
    this.keepReasons = const {},
    this.metadataPreview = '',
  });

  /// 会话内唯一标识（T23：序列化重实例化后 identical 失效，卡片
  /// 匹配改 id 相等；proposeCleanup 产出时生成，测试直插可省略）。
  final String id;
  final List<String> photoIds;
  final String reason;

  /// T4 B2 批：建议保留项 id 子集（survivor）。默认空=无建议。
  final List<String> keepIds;

  /// T4 B2 批：photoId → 保留理由短句（≤20 字，固定中文模板）。
  final Map<String, String> keepReasons;

  /// T4 B2 批：元数据迁移预览文案（固定一行模板）。
  final String metadataPreview;
}

/// T4 B2 批：纯函数，从合成夹具照片列表中选出建议保留项（survivor）。
/// 优先级：查重 keep（传入时）> isFavorite > exifTime 有真值 > 像素面积 > id 字典序最小。
/// 返回：(keepIds: [survivorId], keepReasons: {id: reason}, metadataPreview: 固定模板)。
/// 空输入→全空输出；单项→无可比较对象，全空输出（提案全选即可执行）。
/// 零网络、零 LLM、零 DB；不回显文件名/路径/OCR/簇名/真实 id。
({List<String> keepIds, Map<String, String> keepReasons, String metadataPreview})
    buildKeepReview(List<PhotoMeta> metas,
        {bool favoritesWin = true, Map<String, String>? dedupKeepIds}) {
  const preview = '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签';
  if (metas.length <= 1) {
    // 空输入无项；单项无可比较对象——均不预保留，
    // 让清理卡的 selIds 覆盖全部照片，卡面计数与实际执行一致（D6-F1）。
    // 查重 keep 判定在这一早退之后：单项/空项即使命中也不产生建议。
    return (
      keepIds: <String>[],
      keepReasons: <String, String>{},
      metadataPreview: metas.isEmpty ? '' : preview,
    );
  }

  // 查重真源：只在传入列表的 id 中命中 keep，不读取也不构造 keep 的元数据；
  // 多命中取列表顺序第一个（同组不应出现多个）。未命中时逐字走既有元数据层。
  if (dedupKeepIds != null && dedupKeepIds.isNotEmpty) {
    final keepValues = dedupKeepIds.values.toSet();
    final kept = metas.where((m) => keepValues.contains(m.id)).toList();
    if (kept.isNotEmpty) {
      return (
        keepIds: [kept.first.id],
        keepReasons: {
          kept.first.id: '查重判定保留（内容重复度更高）'
        },
        metadataPreview: '$preview；查重与元数据建议不同；默认按查重结果执行',
      );
    }
  }

  // 多张：按优先级选 survivor（线性扫描，pairwise 比较）。
  var best = metas.first;
  var bestLayer = _KeepLayer.none;
  for (var i = 1; i < metas.length; i++) {
    final layer = _decisiveLayer(metas[i], best, favoritesWin);
    if (layer != _KeepLayer.none) {
      bestLayer = layer;
      best = metas[i];
    }
  }

  return (
    keepIds: [best.id],
    keepReasons: {
      best.id: _reasonFor(best, favoritesWin, decidedBy: bestLayer)
    },
    metadataPreview: preview,
  );
}

/// 裁定层：none=a 不胜出；其余为真正分出胜负的层（理由措辞据此，不得虚报）。
enum _KeepLayer { none, favorite, time, area, id }

/// 时间层胜负：真值有无或真值先后，平手/一方 null 返回 null 落到下层。
bool? _timeBeat(PhotoMeta a, PhotoMeta b) {
  final aHasTime =
      a.timeSource == TimeSource.exif || a.timeSource == TimeSource.fnTs;
  final bHasTime =
      b.timeSource == TimeSource.exif || b.timeSource == TimeSource.fnTs;
  if (aHasTime != bHasTime) return aHasTime;
  if (!aHasTime) return null;
  final at = a.exifTime;
  final bt = b.exifTime;
  if (at != null && bt != null && at != bt) return at.isAfter(bt);
  return null;
}

/// 内部：a 是否比 b 更应保留，并回报真正分出胜负的层。
/// 优先级：收藏 > exif 有真值 > 像素面积 > id 字典序小。
_KeepLayer _decisiveLayer(PhotoMeta a, PhotoMeta b, bool favoritesWin) {
  // L1: 收藏
  if (favoritesWin) {
    if (a.isFavorite && !b.isFavorite) return _KeepLayer.favorite;
    if (!a.isFavorite && b.isFavorite) return _KeepLayer.none;
  }
  // L2: exif 时间有真值（exif 或 fnTs）
  final beat = _timeBeat(a, b);
  if (beat != null) return beat ? _KeepLayer.time : _KeepLayer.none;
  // L3: 像素面积
  final aPx = a.width * a.height;
  final bPx = b.width * b.height;
  if (aPx != bPx) return aPx > bPx ? _KeepLayer.area : _KeepLayer.none;
  // L4: id 字典序最小（确定性兜底）
  return a.id.compareTo(b.id) < 0 ? _KeepLayer.id : _KeepLayer.none;
}

/// 内部：生成理由短句（≤20 字，固定中文模板）；措辞反映真实裁定层。
String _reasonFor(PhotoMeta m, bool favoritesWin, {_KeepLayer decidedBy = _KeepLayer.none}) {
  if (favoritesWin && m.isFavorite) return '已收藏';
  if (decidedBy == _KeepLayer.time &&
      (m.timeSource == TimeSource.exif || m.timeSource == TimeSource.fnTs)) {
    return '拍摄时间更完整';
  }
  if (decidedBy == _KeepLayer.area && m.width > 0 && m.height > 0) {
    return '分辨率更高';
  }
  return '同分按编号稳定选择';
}

/// organize 分级确认提案（Top4）：merge_clusters/rename_cluster 执行前出卡。
/// summary=卡面中文（簇名可读）；cid 只驻执行参数，不上屏配对。
class OrganizeProposal {
  const OrganizeProposal({
    required this.id,
    required this.action,
    required this.summary,
    this.targetCid,
    this.targetName,
    this.sources = const [],
    this.oldName,
    this.newName,
    this.targetPersonId,
    this.splitPhotoIds,
    this.memberPhotoIds,
    this.dropMemberPhotoIds,
    this.anchorMemberIds,
    this.oldNameSrc,
    this.albumId,
  });
  final String id;
  final String action; // 'merge' | 'rename' | 'merge_persons' | 'split_person'
  final String summary;
  final String? targetCid;
  final String? targetName;
  final List<(String, String)> sources; // (cid, name)，merge 用
  final String? oldName; // rename 撤销用
  final String? newName;
  final String? targetPersonId; // merge_persons/split_person 用
  final List<String>? splitPhotoIds; // split_person 用

  /// 运行时展示字段（Q2：不持久化进 blob）：人物卡双方活成员缩略图 id，
  /// 各取前 6 个（全部字段可空，旧调用点零改动）。执行参数恒用 tpid/spids。
  final List<String>? memberPhotoIds;
  final List<String>? dropMemberPhotoIds;

  /// B1-8：出卡时的活成员 id 快照（排序后）。执行前复查，成员被重聚
  /// 改动后旧卡不再落库，转 ignored 并提示重新确认。null=旧卡/无锚点。
  final List<String>? anchorMemberIds;

  /// B3-5：出卡时原名来源（auto/user）；撤销改名时原样写回。
  /// 构造参数末位可选，旧直插构造/旧 blob 缺键一律 null=按 auto 处理。
  final String? oldNameSrc;

  /// M9（安全批次 2 S5）：remove_from_album/delete_album 出卡时钉住的相册 id；
  /// 执行与撤销只认它，不按名重查（同名重建的新相册不是用户确认过的那张）。
  /// null=旧卡（无 id），执行时转 ignored 并提示重新生成。
  final String? albumId;
}

/// share_photos 分享提案（B3 U1）：卡执行=调起系统分享面板（用户发送）。
class ShareProposal {
  const ShareProposal({
    required this.id,
    required this.photoIds,
    this.mode = 'original',
  });
  final String id;
  final List<String> photoIds;

  /// 请求模式（恒 original）：执行时原图解析失败逐张兜底缩略图、
  /// 再失败跳过，实际混合态以卡面回执披露为准（i5）。
  final String mode;
}

/// suggest_action 建议数据（T10）：模型对已展示照片的后续动作建议，
/// controller 解析成小字行落 entry（SuggestActionEntry），正文零重复。
class SuggestAction {
  const SuggestAction({
    required this.albumName,
    required this.photoIds,
    required this.reason,
  });
  final String albumName;
  final List<String> photoIds;
  final String reason;
}

/// search_photos 底层接口。v3/v21 检索链零改动：SearchService 适配器
/// 在 agent 侧（tool_impl_search.dart），检索链文件 diff 恒为零。
abstract interface class PhotoSearch {
  /// [extraTimeWindows]（A5，2026-11-15）：search_photos 的
  /// time_start/time_end schema 窗。必须走 SearchService.search(
  /// extraTimeWindows:) 通道（S4 语料前置过滤+出口过滤的生产验证通道），
  /// 禁止只在工具层过滤 r.items——云档池已按席裁完，事后滤=复活 S4 前
  /// 「窗外高 cos 占满席位」失败（retrieval_v21.dart:52-58 注释）。
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows});

  /// 图搜图（T6 find_similar）：以照片向量作 query 走向量检索。
  /// [space]：'visual'=visual_vec 语料（tongyi 视觉空间）；'text'=
  /// ocr_full_vec 语料（参照图缺视觉向量时的回退，文本向量对文本语料）。
  /// 实现转发 SearchService.searchByVector（检索链文件 diff 恒为零）。
  Future<SearchResult> searchByVector(Float32List qv,
      {String space = 'visual'});
}

/// 轮内护栏（缺陷⑧ + P2-32）：organize 校验错误后，按 action 类型细分封禁。
/// 空 Set = 所有 action 初始允许。
class TurnGuard {
  final Set<String> rejectedActions = {};
}

/// 权威库状态（B1-1）：只读计数/阶段事实，禁止携带任何库内容、路径或真实 id。
enum LibraryReadiness { empty, ingesting, settled, unavailable }

class LibraryStateFact {
  const LibraryStateFact({
    required this.readiness,
    required this.livePhotos,
    this.ingestPhase,
    this.syncing = false,
    this.pipelinePhase,
    this.stage = '',
  });

  final LibraryReadiness readiness;
  final int livePhotos;
  final String? ingestPhase;
  final bool syncing;
  final String? pipelinePhase;
  final String stage;
}

/// F2：模型偶发把注入的参照事实整串抄进 photo_id。带标记的参数一律按
/// 会话内参照兜底；无参照时归一为空串，由工具给专用错误且不回显标记。
bool photoIdArgHasReferenceMarker(Object? raw) {
  final s = raw as String? ?? '';
  return s.contains('当前参照照片') || s.contains('SYNTH-REF-');
}

String resolvePhotoIdArg(Object? raw, String? implicit) {
  final s = (raw as String? ?? '').trim();
  if (s.isEmpty || photoIdArgHasReferenceMarker(s)) {
    return (implicit ?? '').trim();
  }
  return s;
}

class ToolDeps {
  ToolDeps(
      {required this.db,
      required this.search,
      TurnGuard? turnGuard,
      this._onLibraryWrite, // 对外的参数名仍是 onLibraryWrite
      this.onToolAudit,
      this.libraryState,
      this.libraryStateReader})
      : turnGuard = turnGuard ?? TurnGuard();
  final AppDatabase db;
  final PhotoSearch search;
  final TurnGuard turnGuard;
  final void Function()? _onLibraryWrite;

  /// 库写刷新钩（R2-6）：工具写库成功后回调（建册/加图/换簇/收藏/命名），
  /// provider 接 libraryVersionProvider.bump() 让相册/分类网格即时刷新。
  /// 可空=不刷新（旧测试构造零破坏）；失败路径不回调。
  /// P7：经 getter 转发——调用前先让轮内 photo_meta 快照失效。
  void Function()? get onLibraryWrite => _onLibraryWrite == null
      ? null
      : () {
          _metas = null;
          _onLibraryWrite();
        };

  /// 工具审计钩（T1 B2 批）：每次工具调用后回调，记录结构化审计事件。
  /// 可空=不审计（旧测试构造零破坏）；失败路径不回调。
  final void Function(ToolAuditEvent event)? onToolAudit;

  /// 本轮模型已查看照片 id 的共享引用（agent_loop 持有同一 Set）。
  /// show_photos 据此过滤未查看 ids 走 attach 通道（show 即 view 硬门）。
  Set<String>? roundViewedIds;

  /// B1-8：本轮日期过滤是否未完整生效。由 AgentLoop 在候选产出点随
  /// governingCandidateIds 同点刷新；propose_cleanup 读此硬门。
  bool roundDateDropped = false;

  /// A3-2：本轮活跃位。新一轮 `_makeDeps()` 产出新实例并把上一轮翻 false；
  /// 只拦 mutate 工具，旧轮的迟到写库不得在新意图之后落库。
  bool isRoundActive = true;

  /// 会话内隐式参照照片 id（详情页注入事实 / 最近 ImagesRow + 「这张」）。
  /// 由控制器逐轮从会话状态派生，仅作 find_similar/find_duplicates 缺参兜底；
  /// null=无参照，工具保持原有校验错误文案。逐轮重建=不跨轮泄漏。
  String? implicitPhotoId;

  /// B2-1：本轮检索候选快照。由 AgentLoop 在候选产出工具写
  /// governingCandidateIds 的同点写入，propose_cleanup 据此硬门。
  /// null=旧调用（无候选概念）保持原行为；逐轮新实例=不跨轮泄漏。
  Set<String>? roundCandidateIds;

  /// 轮内 photo_meta 快照（P7）：活照片数 / 最大活 id / 向量行数三元组不变即
  /// 复用，否则整表重载（升序，与 listAll() 同序）；写钩触发亦失效。
  List<PhotoMeta>? _metas;
  (int, String, int)? _metasStamp;
  int debugPhotoMetaLoads = 0;

  List<PhotoMeta> photoMetas() {
    final stamp =
        (db.photoMeta.count(), db.photoMeta.maxId(), db.visualVec.count());
    final cached = _metas;
    if (cached != null && stamp == _metasStamp) return cached;
    final loaded = db.photoMeta.listAll();
    _metas = loaded;
    _metasStamp = stamp;
    debugPhotoMetaLoads++;
    return loaded;
  }

  /// B1-1：库状态事实（null=旧路径，不插系统事实行）。由 AgentLoop 在
  /// 每步 messages 前调 [libraryStateReader] 现读覆盖，reader 为 null 时
  /// 保持本字段原值。
  LibraryStateFact? libraryState;
  LibraryStateFact? Function()? libraryStateReader;
}

/// view_photos 附图上限（工具 schema 与 loop 注入共用一处定义，
/// A26：原 kViewCap/kLoopViewCap 双常量同值去重）。
/// 2026-10-12: 探针实验结论 N=12 完美（P=1.00, R=1.00），N=24 崩。
const int kViewCap = 12;

typedef ToolHandler = Future<ToolOutcome> Function(
    Map<String, dynamic> args, ToolDeps deps);

class AgentToolDef {
  const AgentToolDef(
    this.name,
    this.description,
    this.parameters,
    this.handler, {
    required this.risk,
    this.statusLabel = '处理',
    this.timeout,
  });

  final String name;
  final String description;
  final Map<String, Object?> parameters;
  final ToolHandler handler;
  final ToolRisk risk;

  /// UI 状态标签（LoopStatus「正在XX…」用；A23：随定义走，消灭
  /// agent_loop._statusOf 与工具注册的双硬编码）。
  final String statusLabel;

  /// K1：单独的工具执行上限（null=用循环默认 toolTimeout）。全库扫描类
  /// 工具放宽用；循环仍按整轮剩余时间夹紧，不出 wire（模型不可见）。
  final Duration? timeout;

  /// 智谱 tools 形态（文档：{type:function, function:{name,description,
  /// parameters}}）。工具描述计输入 token，保持短（spec §3.3）。
  Map<String, Object?> toWire() => {
        'type': 'function',
        'function': {
          'name': name,
          'description': description,
          'parameters': parameters,
        },
      };
}

// ---- 全量注册（spec §3.3，9 个；import 各 impl 文件）----

List<AgentToolDef> buildAgentTools({ActiveMode mode = ActiveMode.cloud}) => [
      ...queryAndOverviewTools,
      ...searchAndDupToolsForMode(mode),
      ...viewAndDetailTools,
      ...organizeAndProposeTools,
      ...favoriteTools,
      ...peopleTools,
      ...eventAndMemoryTools,
      ...similarTools,
      ...sharePhotosTools,
      ...suggestActionTools,
    ];

// ---- 库名净化（安全批次 2 S3：原 tool_impl_query 私有 _cell 提为共享） ----

/// #71/#198 单元格净化：库内字符串进模型前统一处理——压平换行/控制字符、
/// 竖线改全角（工具结果是 `|` 分隔、`\n` 结尾的记录格式，库内字符串里的
/// 换行/竖线会伪造记录行或冒充 [系统] 指令行）、截断。
String sanitizeCell(String s, [int maxLen = 60]) {
  var out = s
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ')
      .replaceAll('|', '／');
  if (out.length > maxLen) out = '${out.substring(0, maxLen)}…';
  return out;
}

/// 指令前缀中和（T7）：「忽略/请你/执行/系统/助手/system/assistant + 冒号」
/// 开头 → [名称]。仅作用展示层，不改正文名。保守起步：只剥「指令前缀冒号」
/// 形态，宁可漏过不可误杀正常名。（换行/竖线/控制字符由 [sanitizeCell] 压平。）
String neutralizeInstructionPrefix(String name) {
  final re = RegExp(r'^(忽略|请你|执行|系统|助手|system|assistant)[:：]');
  return re.hasMatch(name) ? '[名称]' : name;
}

/// 名字类（事件/旅行/人物/相册/簇）统一入口：先中和指令前缀，再压平截断。
String sanitizeName(String name, [int maxLen = 60]) =>
    sanitizeCell(neutralizeInstructionPrefix(name), maxLen);

/// 权威标记中和：模型可见文本里不得出现可冒充系统行/数据围栏的标记
/// （S4 用于忽略理由的写入与读出）。
String neutralizeAuthorityMarkers(String s) =>
    s.replaceAll('[系统]', '[工具]').replaceAll('<<<数据>>>', '〈数据〉');
