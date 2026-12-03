/// AgentLoop（spec §3.2）：GLM 循环 = 调用 → tool_calls 逐个执行回传 →
/// 再调用……直到无 tool_calls / 整轮 120s 超时。
/// 步数无上限（2026-10-03 用户拍板撤销）；整轮 120s 超时是唯一循环兜底。
/// 图片消息轮末焚毁（spec §3.4 权衡：缓存不可控，焚毁锁死一次性视觉成本）。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';

import '../../data/llm/agent_client.dart';
import '../local_mode/active_mode.dart';
import '../pipeline/pipeline_controller.dart' show pipelineStageLabel;
import 'agent_prompt.dart';
import 'agent_tools.dart';
import 'agent_tuning.dart';

void _dlog(Object? msg) {
  if (kDebugMode) debugPrint('[agent] $msg');
}

sealed class AgentLoopEvent {}

class LoopStatus extends AgentLoopEvent {
  LoopStatus(this.label, {this.step, this.elapsedSec});
  final String label;

  /// 当前工具轮次（Top1 进度感；null=非 loop 来源的旧事件/测试桩）。
  final int? step;

  /// 事件发出时已耗时秒（Top1；Timer 在 controller 侧续跳）。
  final int? elapsedSec;
}

class LoopTextDelta extends AgentLoopEvent {
  LoopTextDelta(this.text);
  final String text;
}

/// 系统小字行（中断披露）：controller 落独立 sys entry，
/// 不拼进助手历史正文；模型文本照旧走 LoopTextDelta。
class LoopSystemNote extends AgentLoopEvent {
  LoopSystemNote(this.text);
  final String text;
}

class LoopViewed extends AgentLoopEvent {
  LoopViewed(this.photoIds);
  final List<String> photoIds;
}

class LoopProposal extends AgentLoopEvent {
  LoopProposal(this.proposal, {this.viewedCount});
  final CleanupProposal proposal;

  /// 本轮已查看照片数（view_photos 参数并集，运行时数据）。
  /// null = 未追踪或无查看，UI 不渲染。
  final int? viewedCount;
}

class LoopOrganizeProposal extends AgentLoopEvent {
  LoopOrganizeProposal(this.proposal);
  final OrganizeProposal proposal;
}

class LoopShareProposal extends AgentLoopEvent {
  LoopShareProposal(this.proposal);
  final ShareProposal proposal;
}

/// suggest_action（T10）：纯建议事件——controller 解析成小字行落 entry。
class LoopSuggest extends AgentLoopEvent {
  LoopSuggest(this.suggestion);
  final SuggestAction suggestion;
}

class LoopDone extends AgentLoopEvent {
  LoopDone(this.newHistory, {this.interrupted = false, this.stopReason});
  final List<WireMessage> newHistory;

  /// 整轮超时/SSE 静默等中断终态——控制器据此给「中断」而非「完成」。
  final bool interrupted;

  /// 中断成因（A2-2 单一终态真源）：timeout/silence/cancelled；正常轮 null。
  /// A2-2 只声明 cancelled 位（恒 false），A2-3 才接真取消源。
  final String? stopReason;
}

/// T-B1：候选消歧事件——final answer 后仍有未查看候选时随答案同轮发出。
/// groups 内只放 raw photo id，展示上限 3 组×3 ids。
class LoopDisambiguation extends AgentLoopEvent {
  LoopDisambiguation(this.groups);
  final List<List<String>> groups;
}

/// T-B1：分组输出上限（仅展示，不是触发门槛）。
const int kDisambigGroupCap = 3;
const int kDisambigGroupCountCap = 3;

/// B1-1：库状态系统事实行（纯函数，零库内容/id）。null 不插行；阶段名
/// 只用固定中文标签，不拼英文 slug。
String libraryStateFactLine(LibraryStateFact? fact) {
  if (fact == null) return '';
  switch (fact.readiness) {
    case LibraryReadiness.empty:
      return '[系统事实] 当前库无活照片（尚未入库或还没有照片）；若用户要找图/查重/整理，先说明库里还没有照片。';
    case LibraryReadiness.ingesting:
      final stage = fact.ingestPhase == 'scanning'
          ? '扫描中'
          : fact.syncing
              ? '同步中'
              : (pipelineStageLabel(fact.stage) ?? '识别中');
      return '[系统事实] 正在入库/识别（阶段：$stage），当前已落库 ${fact.livePhotos} 张；下面的计数是当前快照，仍会变化。';
    case LibraryReadiness.settled:
      return '[系统事实] 库已入库完成，当前 ${fact.livePhotos} 张活照片。';
    case LibraryReadiness.unavailable:
      return '[系统事实] 资料库暂不可用，不要声称已核对库内容。';
  }
}

/// T-B2：按合成 nonce 精确剥离注入事实行（null/空 nonce 时原样返回）。
/// 只删 role=='user' 且 String content 含该 nonce 的消息；同文但无 nonce
/// 的真实用户消息、带其他 nonce 的注入行均保留。
List<WireMessage> stripHistoryFactByNonce(
    List<WireMessage> history, String? nonce) {
  if (nonce == null || nonce.isEmpty) return history;
  return [
    for (final m in history)
      if (!(m['role'] == 'user' &&
          m['content'] is String &&
          (m['content'] as String).contains(nonce)))
        m,
  ];
}

/// 交付前窄化：保守照片 id 引用识别——`p0` 后接数字（真库 p0002 形态），
/// 或独立的 7 位以上数字串（1000000252 形态）。两侧要求非字母/数字边界，
/// 日常词（如 `p1`、版本号 `2026.11`）不误判；宁可漏拦也别把正常问句压掉。
final RegExp photoIdLikePattern = RegExp(r'(?<![A-Za-z0-9])(?:p0\d+|\d{7,})(?![A-Za-z0-9])');

bool textMentionsPhotoId(String text) => photoIdLikePattern.hasMatch(text);

/// B3-10：注入参照事实的 nonce token（真实 nonce 含连字符，固定形状）。
final RegExp kSynthRefTokenPattern =
    RegExp(r'SYNTH-REF-SYNTH-DQ-[0-9a-f]{8}-[0-9]+');

/// 流式只删完整落在单个 delta 内的注入 token；不碰标点、中文与 id，
/// 跨 delta 切开的碎片留到终答 scrub（落库文本是唯一真源）。
String stripStreamNonce(String delta) =>
    delta.replaceAll(kSynthRefTokenPattern, '');

/// B3-10：整 token 扫描（显式边界；p0NN、7+位数字、cNN）。
final RegExp _assistantInternalIdPattern =
    RegExp(r'(?<![A-Za-z0-9])(p0\d+|\d{7,}|c\d+)(?![A-Za-z0-9])');

/// 单次同步替换：不查库、不 await、不重扫替换结果。三个参数由调用方
/// 先同步构造（见 [_scrubContext]），回调只做映射。
String scrubAssistantText(String text, Map<String, int> photoOrdinals,
        Set<String> knownPhotoIds, Map<String, String> clusterNames) =>
    text.replaceAllMapped(_assistantInternalIdPattern, (m) {
      final token = m.group(0)!;
      if (token.startsWith('c')) return clusterNames[token] ?? token;
      if (token.startsWith('p0')) {
        final n = photoOrdinals[token];
        return n == null ? '' : '上面第 $n 张';
      }
      if (!knownPhotoIds.contains(token)) return token;
      final n = photoOrdinals[token];
      return n == null ? '' : '上面第 $n 张';
    }).replaceAll(kSynthRefTokenPattern, '');

/// 问句形态：中文问号/英文问号/「吗」/「哪」/「是不是」/「有没有」任一出现即算。
/// 只认显式标记，行动请求（如「翻译这份」）不弹消歧卡。
final RegExp questionMarkerPattern = RegExp(r'[？?]|吗|哪|是不是|有没有');

bool textHasQuestionMarker(String text) => questionMarkerPattern.hasMatch(text);

/// 工具回执里的内联文档 OCR（appendDocInlineOcr 的 `--- id OCR ---` 段）
/// 即文本证据已进模型上下文——此轮不再弹「没看过」消歧卡。
bool toolResultHasInlineText(String text) => text.contains(RegExp(r'---\s+\S+\s+OCR\s+---'));

/// 交付前窄化：消歧卡七门槛全成立才出——问句形态/无 id 引用/本轮有候选
/// 产出工具且无提案卡/零实看/零内联文本证据/≥2 个不同候选簇（每簇至少 1 张
/// 候选，未归簇不计）/终答不引用具体照片 id。[qualifyingClusterCount] 由
/// [qualifyingDisambigClusterCount] 同口径算出，纯函数显式入参，模型自述不算。
bool shouldDisambiguate({
  required String userText,
  required String finalText,
  required List<String>? governingCandidateIds,
  required Set<String> confirmedSet,
  required bool sawCandidateProducer,
  required bool sawProposal,
  required bool sawInlineTextEvidence,
  required int qualifyingClusterCount,
}) {
  final candidates = governingCandidateIds ?? const <String>[];
  return textHasQuestionMarker(userText) &&
      !textMentionsPhotoId(userText) &&
      confirmedSet.isEmpty &&
      candidates.isNotEmpty &&
      sawCandidateProducer &&
      !sawProposal &&
      !sawInlineTextEvidence &&
      qualifyingClusterCount >= 2 &&
      !textMentionsPhotoId(finalText);
}

/// B1-8：候选里出现的不同簇 id 个数（每簇 ≥1 候选即计 1），未归簇候选
/// 不计数。与 [disambiguationGroups] 同口径，只计数不构造展示组。
int qualifyingDisambigClusterCount(
  List<String>? candidateIds,
  Map<String, String> membershipById,
) {
  final ids = (candidateIds ?? const <String>[]).toSet();
  final counts = <String, int>{};
  for (final id in ids) {
    final cid = membershipById[id];
    if (cid != null) counts[cid] = (counts[cid] ?? 0) + 1;
  }
  return counts.length;
}

/// B1-8：纯函数分组——按候选簇首次出现顺序构造分组，单例簇也可成组，
/// 未归簇候选不进组；[shootTimeById] 保留参数位兼容旧调用（同日邻近组停用）。
/// 输出至多 [groupCountCap] 组、每组至多 [groupSizeCap] 个 raw id。
List<List<String>> disambiguationGroups(
  List<String> candidateIds,
  Map<String, String> membershipById,
  Map<String, DateTime?> shootTimeById, {
  int groupSizeCap = kDisambigGroupCap,
  int groupCountCap = kDisambigGroupCountCap,
}) {
  if (groupSizeCap <= 0 || groupCountCap <= 0 || candidateIds.isEmpty) {
    return const [];
  }
  // B1-8：按候选顺序收集簇内成员（成员稳定的候选序即展示序），
  // 未归簇候选不进组；单例簇也保留为一个可点分组。
  final byCluster = <String, List<String>>{};
  for (final id in candidateIds) {
    final cid = membershipById[id];
    if (cid != null) (byCluster[cid] ??= []).add(id);
  }
  final groups = <List<String>>[];
  for (final ids in byCluster.values) {
    if (groups.length >= groupCountCap) break;
    groups.add(List<String>.from(ids.take(groupSizeCap)));
  }
  return groups;
}

const String kLoopFallback =
    '（已超时，以上是目前查到的结果。可以换个说法让我继续。）';

/// P4：整轮到期而本轮尚无任何结果（没吐字、没有工具回执）时的兜底——
/// 空结果轮说「以上是目前查到的结果」失实。须以「（已超时，」开头（既有
/// 测试靠这两个关键词判成因）。
const String kLoopFallbackEmpty =
    '（已超时，这一轮还没查出结果。可以稍后重试，或换个问法。）';

/// A1-5：工具失败的系统披露小字——只拼已注册工具的定义名，不回显异常原文。
String kToolTimeoutNotice(String tool) =>
    '本轮工具超时，结果可能不完整（工具：$tool）';

/// P4：工具超时回执。全库查重（find_duplicates）是 O(n²) 全库扫描，在途
/// 扫描不随工具超时取消、算完后下次调用直接命中缓存——「换参数/缩小范围」
/// 不会更快，照实说扫描仍在后台继续；其它工具原句不变。
String toolTimeoutReceipt(String tool, Duration limit) =>
    tool == 'find_duplicates'
        ? '全库查重没在 ${limit.inSeconds} 秒内算完，扫描仍在后台继续。'
            '换参数不会更快；可以先问别的，稍后再让我找重复照片就能直接拿到结果。'
        : '工具超时（${limit.inSeconds} 秒），可换参数或缩小范围重试';

String kToolFailureNotice(String tool) =>
    '本轮工具执行失败，结果可能不完整（工具：$tool）';

/// 安全批次 2（D2）：单轮预算到顶的系统小字——每类每轮至多一次；回执里
/// 另有给模型的同句，让它请用户再发一条消息而不是反复重试。
const String kWriteCapNote = '本轮修改操作已达上限（5 项），其余没有执行；要继续请再发一条消息';
const String kCallCapNote = '本轮查询次数较多，已到上限；要继续请再发一条消息';
const String kAttachCapNote =
    '本轮查看的照片已达上限（$kRoundAttachCap 张），后面的没有查看；要继续请再发一条消息';

/// m14：写工具 handler 体内无 await（源码锁测试钉死），超时不可能发生在落库途中。
const String kWriteTimeoutText = '本轮这项修改没有执行（工具超时前未落库）';
String kWriteTimeoutNotice(String tool) => '本轮有一项修改超时，未执行（工具：$tool）';

/// #307：SSE 静默中断的回退文案——与整轮到期（kLoopFallback）成因分流。
/// 静默守卫可能在远未到 120s 时触发，此时「已超时」是错误归因。
const String kLoopFallbackSilence =
    '（连接中断，以上是目前查到的结果。可以换个说法让我继续。）';

/// P4：连接中断且本轮尚无任何结果时的兜底（须以「（连接中断，」开头）。
const String kLoopFallbackSilenceEmpty =
    '（连接中断，这一轮还没查出结果。可以稍后重试，或换个问法。）';

const String kLoopEmptyReply = '（这次没收到有效回复，请换个说法再试一次）';

/// 交付前兜底披露：零工具调用却引用具体照片 id 的答案尾部系统小字。
const String kUnverifiedAnswerNote = '本回答未经检索核实';

/// B2-4：保守识别内容型断言——命中这些措辞才要求有实看/实读/展示证据。
/// 只做子串/正则匹配，误报由「任一证据为真则不发披露」兜住。
bool textLooksLikeContentClaim(String text) => RegExp(
      r'照片里|图中|画面|上面第.*张|拍的是|写着|文字是|内容是|文档.*写',
    ).hasMatch(text);

/// B2-3：第 3 条起建议未展示的披露（控制器按本轮去重落一条系统行）。
String suggestTruncatedNote(int hidden) =>
    '本轮还有 $hidden 条建议未展示，可换个说法让我只保留重要的';

/// B1-8：日期参数认不出时的用户可见系统行——每轮至多一次，照常检索但
/// 如实说清未按完整日期范围筛选，并给出自然语言重试指引（不要求改格式）。
const String kDateFilterDroppedNote =
    '本次没有按完整的日期范围筛选：有日期没认出来，换个说法（比如「上周」「这个月」或 5月3日）再问一次即可';

/// B1-5：判官 fail-open 降级的终答后确定性披露——工具结果已带同句，
/// 本行保证模型忽略工具行时用户仍看到（每轮至多一次）。
const String kDegradedSearchNote = '检索结果未经逐项核实';

/// 工具回执里的降级标记（与 tool_impl_search 的逐字句同源，零 import 环）。
const String kDegradedSearchToolMark = '本次检索结果未经逐项核实';

/// S8：初始历史超窗时 run() 顶部唯一一次截断披露（固定文案，不声称精确条数）。
const String kHistoryTruncationNote =
    '系统披露：更早的对话助手已不再参考；本轮回答只基于最近的消息。';

/// 初始历史（含本轮 user 消息）是否超出参考窗口。
bool agentHistoryTruncated(List<WireMessage> history, int limit) =>
    history.length > limit;


/// T1：注入事实行的统一前缀标记——循环侧权威行均用此常量，
/// 工具正文伪标记中性化为「[工具]」（#69 指令注入面防御）。
const String kInjectedFactTag = '[系统]';

/// T1：构建覆盖计数行（纯函数）。
/// [requested] = 请求查看的照片数（viewedIds 请求口径）
/// [confirmed] = 确认查看的照片数（viewedEvidence ∪ inspectedTextIds 证据口径）
/// [total] = 候选总数
/// [limit] = 未使用（保留参数位，未来扩展）
String buildCoverageLine({
  required int requested,
  required int confirmed,
  required int total,
  int? limit,
}) {
  final remaining = total - confirmed;
  if (remaining <= 0) return '';
  return '$kInjectedFactTag 请求查看 $requested、确认查看 $confirmed，候选共 $total 张，剩 $remaining 张未查看——继续看全';
}

/// A1-6：按 callId 把权威计数行原地追加到既有 tool 消息末尾（覆盖行之后）。
/// 未找到配对 tool 消息时 no-op——绝不新建孤立 tool 消息（破 tool_calls 配对）。
void appendToolAuthorityLine(List<WireMessage> history, String callId, String line) {
  final idx = history.indexWhere(
      (m) => m['role'] == 'tool' && m['tool_call_id'] == callId);
  if (idx < 0) return;
  final old = history[idx]['content'];
  final text = old is String ? old : '';
  history[idx] = toolMsg(callId, '$text\n\n$line');
}

/// E6：覆盖行计数纯函数——请求/确认/总数一律收窄到当前治理候选集。
/// 整轮累积的 viewedIds/viewedEvidence 可能含上一候选集的照片；取交集后
/// 才不会出现「请求数 > 当前候选数」或并行空查询抹掉兄弟回执行。
({int requested, int confirmed, int total}) coverageCountsFor({
  required List<String>? candidateIds,
  required Set<String> viewedIds,
  required Set<String> confirmedIds,
}) {
  final candidates = (candidateIds ?? const <String>[]).toSet();
  return (
    requested: candidates.intersection(viewedIds).length,
    confirmed: candidates.intersection(confirmedIds).length,
    total: candidates.length,
  );
}
/// K1：本次工具调用可等待的上限 = 工具自己的上限（缺省用循环默认），再按
/// 整轮剩余时间夹紧。整轮已无余量时给最小正值——Future.timeout 对
/// Duration.zero 的语义是「不限时」，不能传 0；循环顶复查随即收轮。
Duration toolTimeLimit(Duration limit,
    {required Duration roundTimeout, required Duration elapsed}) {
  final left = roundTimeout - elapsed;
  if (left <= Duration.zero) return const Duration(milliseconds: 1);
  return limit < left ? limit : left;
}

/// #366：候选产出工具白名单——该类工具被调用即重置治理候选集与组代表
/// （空结果/参数错误早退也清）。view_photos/show_photos 不在列：它们
/// 恒传 candidateIds==null，若一并清空会摧毁刚建立的候选集。
const Set<String> _candidateProducers = {
  'query_photos',
  'search_photos',
  'find_duplicates',
  'find_similar',
  'find_photos_by_person',
};

class AgentLoop {
  AgentLoop({
    required this.client,
    required this.tools,
    required this.thumbDataUri,
    this.roundTimeout = AgentTuning.roundTimeout,
    this.silenceTimeout = AgentTuning.silenceTimeout,
    this.historyLimit = AgentTuning.historyLimit,
    this.toolTimeout = AgentTuning.toolTimeout,
    this.attachTimeout = kAttachTimeout,
    this.defs,
    this.cancelRequested,
    this.cancelNetwork,
  }) : assert(silenceTimeout <= roundTimeout,
            'silenceTimeout 不得超过 roundTimeout（A24 不变式：静默守卫须先于整轮兜底到点）');

  final AgentChannel client;
  final ToolDeps tools;
  final Future<String?> Function(String photoId) thumbDataUri;
  final Duration roundTimeout;
  /// 单步 SSE 流静默上限：无任何事件超过此时长视同悬挂（completion 留
  /// null 走 fallback，部分已流出文本保留）。90s < 整轮 120s。
  final Duration silenceTimeout;
  final int historyLimit;
  /// 单个工具执行上限：悬挂 handler 截断回执，不占满整轮 120s（A8）。
  /// 工具定义可用 [AgentToolDef.timeout] 单独放宽（K1），仍受整轮夹紧。
  final Duration toolTimeout;

  /// M6（安全批次 2）：单步附图整批加载的超时——读盘卡死不再挂住整轮
  /// （#96 只护整轮到期后的情形，此前的运行期读盘挂死会让 busy 永挂）。
  final Duration attachTimeout;
  /// 工具注册表注入点（默认全量注册；测试注入桩工具）。
  final List<AgentToolDef>? defs;

  /// A2-3：唯一停止源的只读探针与网络取消动作；null=无取消能力（测试/旧调用）。
  final bool Function()? cancelRequested;
  final void Function()? cancelNetwork;

  Stream<AgentLoopEvent> run(
      String text, List<WireMessage> priorHistory,
      {String? memoryPrefix, String? stripHistoryFact}) async* {
    bool cancelled() => cancelRequested?.call() ?? false;
    final history = <WireMessage>[...priorHistory, userText(text)];
    // S8：判定只在 run() 顶部对初始历史做一次；多轮工具/结束帧不再重复发。
    if (agentHistoryTruncated(history, historyLimit)) {
      yield LoopSystemNote(kHistoryTruncationNote);
    }
    final mode = await ActiveModePrefs.current();
    final defs = this.defs ?? buildAgentTools(mode: mode);
    final wire = [for (final t in defs) t.toWire()];
    final sw = Stopwatch()..start();
    // #307：中断成因分流——hitRoundDeadline=整轮 120s 到期（while 顶/
    // 流内/工具环三处复查）；hitSilence=SSE 静默悬挂或流提前关闭。
    // 旧 hitTimeout 单标志把两者混为一谈，静默轮在远未到时限时也显示
    // 「已超时」类回退文案，成因不可分辨。
    var hitRoundDeadline = false;
    // P4：空结果轮判定——本轮吐过字或出现过工具回执才算「查到过结果」，
    // 否则兜底句不说「以上是目前查到的结果」。
    final historyBase = priorHistory.length + 1;
    var roundEmittedText = false;
    bool roundHasResult() => roundEmittedText ||
        history.skip(historyBase).any((m) => m['role'] == 'tool');
    var hitSilence = false;
    // A2-2：停因声明位；A2-3 才接真取消源，本任务恒 false 不作真值使用。
    // ignore: dead_code
    var hitCancelled = false;
    var step = 0;
    // T3/E5：请求口径——view_photos 附图 + show_photos 未查看子集的 attach。
    // show 给用户看的证据另记 shownIds（展示即查看）。
    final viewedIds = <String>{};
    tools.roundViewedIds = viewedIds; // show_photos 读本集过滤未查看 ids
    final roundCandidateIds = <String>{}; // 中断覆盖披露：本轮候选集并集（跨工具累积）
    final inspectedTextIds = <String>{}; // get_photo_details 实读成功的 id 并集
    // #365/#368/#E5：披露证据集=真附图 ∪ 文字详情实读 ∪ 已展示图行。
    // shownIds 由 LoopViewed 实际出图行（auto-show + show_photos）落定，
    // 展示即查看（守则13）：已展示的图不得再报 R=0/C=0 或据此弹消歧卡。
    // 仍排除纯请求口径：viewedIds 的超帽请求不得抬高披露数。
    final viewedEvidence = <String>{};
    final shownIds = <String>{}; // T4: 展示给用户的照片 id（auto-show + show_photos）
    final shownOrder = <String>[]; // B3-10: 本轮展示顺序（终答「上面第 N 张」序号）
    final shownEvidence = <String>{}; // E5: 真出图行的 shown id，并入确认口径
    final pendingNotes = <String>[]; // F1: loop notes injected per-round, not persisted in history
    var hiddenSuggestCount = 0; // B2-3: 本轮通过展示门但超出 2 条展示上限的建议数
    List<String>? governingCandidateIds; // T1: 追踪 governing candidateIds
    var dateNoteShown = false; // B1-8：日期系统行每轮至多一次
    List<String>? lastGroupRepIds; // T2: 最近一次 find_duplicates 的 showPhotoIds
    // T-B1：run-scope 触发状态——producer 调用过（含空结果重置）且本轮无提案。
    var sawCandidateProducer = false;
    var sawProposal = false;
    var sawInlineTextEvidence = false;
    var sawAnyToolCall = false;
    // 安全批次 2（D2）：单轮预算计数——写按「执行成功」计数（mutateOk），
    // 调用含只读（callCount），附图累计（attachTotal）；三类到顶小字各至多一次。
    var mutateOk = 0;
    var callCount = 0;
    var attachTotal = 0;
    var writeCapNoted = false;
    var callCapNoted = false;
    var attachCapNoted = false;
    var sawDegradedSearch = false;
    _dlog('send: $text');

    while (true) {
      if (cancelled()) {
        hitCancelled = true;
        break;
      }
      if (sw.elapsed > roundTimeout) {
        hitRoundDeadline = true;
        break;
      }
      step++;
      _dlog('step $step @${sw.elapsed.inSeconds}s');
      // B1-1：每步 messages 前重读权威库状态；reader 本身为 null 时保留
      // 旧值，reader 返回 null（如读失败）则本步不插事实行走旧路径。
      final reader = tools.libraryStateReader;
      if (reader != null) tools.libraryState = reader();
      final factLine = libraryStateFactLine(tools.libraryState);
      final messages = [
        sysMsg(await buildAgentSystemPrompt()),
        if (memoryPrefix != null) sysMsg(memoryPrefix), // T3: inject memory line
        if (factLine.isNotEmpty) sysMsg(factLine), // B1-1: per-step, never persisted
        for (final n in pendingNotes) sysMsg(n), // F1: loop notes fresh each round
        ..._truncate(history),
      ];
      pendingNotes.clear(); // F1: notes injected, clear for next round
      AgentCompletion? completion;
      var emittedText = false;
      // #290：流式已吐出的部分答案累积进缓冲——超时/静默中断轮里
      // completion 留 null，不缓冲的话用户看得见的部分文本不进历史，
      // 下轮模型上下文里这段回答从未存在过。
      final deltaBuf = StringBuffer();
      try {
        await for (final ev in client
            .streamChat(messages: messages, tools: wire)
            .timeout(silenceTimeout)) {
          if (cancelled()) {
            hitCancelled = true;
            cancelNetwork?.call();
            break;
          }
          // #102：整轮硬门必须事件级执行——模型每 <静默窗 滴一条 delta
          // 可无限续命单步 SSE 流（.timeout 按事件间隙计，永不触发；while
          // 顶部复查只护下一轮）。流内复查把 120s 收成硬上界。
          if (sw.elapsed > roundTimeout) {
            hitRoundDeadline = true;
            _dlog('round timeout in sse stream @${sw.elapsed.inSeconds}s');
            break; // 取消订阅；completion 留 null 落下方超时 fallback
          }
          final d = ev.contentDelta;
          if (d != null && d.isNotEmpty) {
            final visible = stripStreamNonce(d);
            if (visible.isNotEmpty) yield LoopTextDelta(visible);
            deltaBuf.write(d);
            emittedText = true;
            roundEmittedText = true;
          }
          if (ev.done != null) completion = ev.done;
        }
      } on TimeoutException {
        // A20：静默悬挂补上下文（completion 必为 null，落下方超时
        // fallback；部分已流出文本保留——emittedText 记录）。
        // #307：只记 hitSilence，不冒充整轮到期。
        hitSilence = true;
        _dlog('silence timeout @step $step after ${sw.elapsed.inSeconds}s '
            '(emittedText=$emittedText)');
      }
      if (completion == null) {
        // A2-3：取消轮不追加「连接中断」fallback；命中 SSE 取消即收轮。
        if (!hitCancelled && !hitRoundDeadline) hitSilence = true;
        // #290：部分答案先落历史（assistant 消息），fallback 消息随后在
        // 循环外追加——模型下轮知道用户读到过这段文本。
        if (deltaBuf.isNotEmpty) {
          history.add(
              assistantMsg(_scrubFinal(deltaBuf.toString(), shownOrder), const []));
        }
        break;
      }
      if (cancelled()) {
        hitCancelled = true;
        cancelNetwork?.call();
        break;
      }
      if (completion.toolCalls.isEmpty) {
        // 2026-11-17 用户裁决：模型一旦给出 final answer（done 帧），本用户轮
        // 立即结束。不再追加无用户输入的合成轮——强制轮诱发复读、谎称核对
        // 与自我批准建册；看全纪律移入 system prompt + 答前工具结果。
        var content = completion.content ?? '';
        if (content.isEmpty && !emittedText) {
          content = kLoopEmptyReply;
        }
        final rawContent = content; // 零工具幻觉披露门读未 scrub 原文。
        content = _scrubFinal(content, shownOrder);
        if (content.isNotEmpty && !emittedText) yield LoopTextDelta(content);
        history.add(assistantMsg(content, const []));
        // 交付前兜底披露：本轮零工具调用且终答含照片 id 样 token——纯编造
        // 风险，终答文本事件之后发 note，controller 将其接在答案气泡末尾。
        final lacksContentEvidence = textLooksLikeContentClaim(content) &&
            viewedEvidence.isEmpty &&
            inspectedTextIds.isEmpty &&
            shownEvidence.isEmpty &&
            !sawInlineTextEvidence;
        if ((!sawAnyToolCall && textMentionsPhotoId(rawContent)) ||
            lacksContentEvidence) {
          yield LoopSystemNote(kUnverifiedAnswerNote);
        }
        if (sawDegradedSearch) {
          yield LoopSystemNote(kDegradedSearchNote);
        }
        // T-B1：状态触发的候选消歧——七门槛全过才在同轮 final answer 后
        // 发事件；零额外模型请求、零合成消息、history 原样。
        final membership = tools.db.clusterDao.loadMembership();
        if (shouldDisambiguate(
          userText: text,
          finalText: content,
          governingCandidateIds: governingCandidateIds,
          confirmedSet: {...viewedEvidence, ...inspectedTextIds, ...shownEvidence},
          sawCandidateProducer: sawCandidateProducer,
          sawProposal: sawProposal,
          sawInlineTextEvidence: sawInlineTextEvidence,
          qualifyingClusterCount: qualifyingDisambigClusterCount(
              governingCandidateIds, membership),
        )) {
          final groups = disambiguationGroups(
              governingCandidateIds!, membership, const {});
          if (groups.isNotEmpty) yield LoopDisambiguation(groups);
        }
        break;
      }
      history.add(assistantMsg(completion.content, [
        for (final tc in completion.toolCalls)
          {
            'id': tc.id,
            'type': 'function',
            'function': {'name': tc.name, 'arguments': tc.arguments},
          }
      ]));
      final attachIds = <String>[];
      final showIds = <String>[];
      // A1-6：按 callId 记录本步工具实际接受的附图/展示请求 id（≤12）。
      // 一轮内 callId 唯一，不覆盖；权威行只配对当前 callId，禁止整轮求和。
      final attachRequestByCall = <String, List<String>>{};
      final showRequestByCall = <String, List<String>>{};
      // (tool_call_id, 建议动作)——A7 批尾校验需按 callId 原地重写回执。
      final suggests = <(String, SuggestAction)>[];
      final historyLenBeforeTools = history.length;
      // T1/E6：追踪需要覆盖计数行的工具（query/view/search_photos）
      // 每次调用快照当时治理候选集——并行兄弟空结果不得篡改本调用的回执行。
      final coverageTools = <String, List<String>?>{}; // callId → 候选集快照
      for (final tc in completion.toolCalls) {
        // 整轮超时复查（仅 while 顶部查一次不够：单步 N 个工具串行执行，
        // 每个 30s 上限，单步可远超 120s 预算且 busy 无停止钮）。
        // T2: 轮超时 break 发生在循环顶、进入下一 tc 前；已在途 tc 的发射必须先完成再 break（防工具调用无审计）
        if (cancelled()) {
          hitCancelled = true;
          cancelNetwork?.call();
          break;
        }
        if (sw.elapsed > roundTimeout) {
          hitRoundDeadline = true;
          _dlog('round timeout in tool loop @${sw.elapsed.inSeconds}s');
          break;
        }
        final swTool = Stopwatch()..start(); // T2: per-tc timing starts here (after round-timeout recheck, before _dlog)
        final startedAt = DateTime.now(); // T2 fix: capture start time immediately after swTool creation
        _dlog('tool: ${tc.name} args=${tc.arguments.length > 160 ? '${tc.arguments.substring(0, 160)}…' : tc.arguments}');
        final def = defs.where((t) => t.name == tc.name).firstOrNull;
        // T2: 审计事件三发射点覆盖七路径（unknown_tool / bad_args / 常规 handler），
        // 每条 tc 恰经其中一点发射一次 tools.onToolAudit?.call(...)。
        ToolRisk risk = ToolRisk.read;
        ToolAuditOutcome outcome = ToolAuditOutcome.ok;
        if (def == null) {
          risk = ToolRisk.read;
          outcome = ToolAuditOutcome.unknownTool;
          history.add(toolMsg(tc.id, '校验错误：没有叫 ${tc.name} 的工具'));
          // T2: emit audit event for unknown_tool
          try {
            tools.onToolAudit?.call(ToolAuditEvent(
              tool: tc.name,
              risk: risk,
              startedAt: startedAt,
              durationMs: swTool.elapsedMilliseconds,
              outcome: outcome,
              toolName: tc.name,
            ));
          } catch (_) {
            _dlog('audit hook failed');
          }
          continue;
        }
        risk = def.risk;
        yield LoopStatus('正在${def.statusLabel}…',
    step: step, elapsedSec: sw.elapsed.inSeconds);
        Map<String, dynamic> args;
        try {
          args = tc.arguments.trim().isEmpty
              ? <String, dynamic>{}
              : jsonDecode(tc.arguments) as Map<String, dynamic>;
        } catch (_) {
          final snippet = tc.arguments.length > 80
              ? '${tc.arguments.substring(0, 80)}…'
              : tc.arguments;
          history.add(toolMsg(
              tc.id, '参数不是合法 JSON（$snippet），请修正重试'));
          outcome = ToolAuditOutcome.badArgs;
          // T2: emit audit event for bad_args
          try {
            tools.onToolAudit?.call(ToolAuditEvent(
              tool: tc.name,
              risk: risk,
              startedAt: startedAt,
              durationMs: swTool.elapsedMilliseconds,
              outcome: outcome,
            ));
          } catch (_) {
            _dlog('audit hook failed');
          }
          continue;
        }
        sawAnyToolCall = true;
        ToolOutcome out;
        var handlerFailed = false;
        // 安全批次 2（D2）：单轮预算门——handler 之前拦。写预算按「执行成功」
        // 计数，出卡不算写；到顶后回执让模型请用户再发一条消息，本轮不再执行
        // 同类操作。审计记 budgetRefused（S2：不进「失败」行）。
        final String? refusal;
        if (callCount >= kRoundToolCallCap) {
          refusal = '本轮工具调用已达上限（$kRoundToolCallCap 次），这项没有执行。'
              '请基于已有结果回答；用户要继续请再发一条消息。';
          if (!callCapNoted) {
            callCapNoted = true;
            yield LoopSystemNote(kCallCapNote);
          }
        } else if (def.risk == ToolRisk.mutate && mutateOk >= kRoundWriteCap) {
          refusal = '本轮修改操作已达上限（$kRoundWriteCap 项），这项没有执行。'
              '请告诉用户：要继续请再发一条消息。';
          if (!writeCapNoted) {
            writeCapNoted = true;
            yield LoopSystemNote(kWriteCapNote);
          }
        } else {
          refusal = null;
        }
        if (refusal != null) {
          history.add(toolMsg(tc.id, refusal));
          try {
            tools.onToolAudit?.call(ToolAuditEvent(
                tool: tc.name,
                risk: risk,
                startedAt: startedAt,
                durationMs: swTool.elapsedMilliseconds,
                outcome: ToolAuditOutcome.budgetRefused));
          } catch (_) {
            _dlog('audit hook failed');
          }
          continue;
        }
        callCount++;
        final limit = toolTimeLimit(def.timeout ?? toolTimeout,
            roundTimeout: roundTimeout, elapsed: sw.elapsed);
        // A3-2：写工具的活跃门——旧轮 Future.timeout 后 handler 仍在后台跑，
        // 新轮入口已把该轮 deps.isRoundActive 翻 false，此处拦在 handler 前。
        // read/cleanup 不受限；已写数据不回滚（无事务），只拦尚未执行的写。
        final roundObsolete = def.risk == ToolRisk.mutate && !tools.isRoundActive;
        try {
          if (roundObsolete) {
            out = const ToolOutcome(
                '本轮已被新消息取代，该操作未执行；请在新回合重试');
            outcome = ToolAuditOutcome.toolError;
            handlerFailed = true;
          } else {
            out = await def.handler(args, tools).timeout(limit);
          }
        } on TimeoutException {
          _dlog('tool ${tc.name} timeout >${limit.inSeconds}s');
          // m14：写工具 handler 体内无 await（源码锁），超时不可能打断落库——
          // 回执如实写「未执行」，不再诱导「可换参数重试」再写一次。
          final isWrite = def.risk == ToolRisk.mutate;
          out = ToolOutcome(isWrite
              ? kWriteTimeoutText
              : toolTimeoutReceipt(def.name, limit));
          outcome = ToolAuditOutcome.timeout;
          handlerFailed = true;
          yield LoopSystemNote(
              isWrite ? kWriteTimeoutNotice(def.name) : kToolTimeoutNotice(def.name));
        } catch (e) {
          final errType = e is FormatException ? 'FormatException'
              : e is StateError ? 'StateError'
              : e is DioException ? 'DioException(${e.type})'
              : e.runtimeType.toString();
          // #58：异常原文可能内嵌 URL/本地路径/库内容（OCR 引文、文件名），
          // 不进模型回执（回执只留安全类型名）；明细仅 debug 日志。
          _dlog('tool ${tc.name} fail: [$errType] $e');
          out = ToolOutcome('工具执行失败：[$errType]（可换参数重试）');
          outcome = ToolAuditOutcome.toolError;
          handlerFailed = true;
          // A2-3/S1：用户主动停止本轮时，终态只留「本轮已中断」一行——工具
          // 回执文本与审计 outcome 照旧记录未完成，但不另发失败披露小字。
          if (!cancelled()) {
            yield LoopSystemNote(kToolFailureNotice(def.name));
          }
        }
        // B1-5：检索降级可见事件累加——工具回执已带同句，本轮末尾
        // 补一条 LoopSystemNote 保证用户可见；只看工具原文，零新事件类型。
        if (out.text.contains(kDegradedSearchToolMark)) {
          sawDegradedSearch = true;
        }
        if (cancelled()) {
          hitCancelled = true;
          cancelNetwork?.call();
          // 本工具已落 outcomes，但不发 proposal/图行/权威行——收轮。
          break;
        }
        // v4：文字详情实读计数（仅成功且未软删的 id 由工具填入）。
        inspectedTextIds.addAll(out.inspectedTextIds);
        if (toolResultHasInlineText(out.text)) sawInlineTextEvidence = true;
        // T3: 累积 attachIds 到 viewedIds（模型主动查看的照片）
        viewedIds.addAll(out.attachPhotoIds);
        attachIds.addAll(out.attachPhotoIds);
        if (out.attachPhotoIds.isNotEmpty) {
          attachRequestByCall[tc.id] = List<String>.from(out.attachPhotoIds);
        }
        // T4: 累积 showPhotoIds 到 shownIds（展示给用户的照片）
        for (final id in out.showPhotoIds) {
          if (shownIds.add(id)) shownOrder.add(id);
        }
        showIds.addAll(out.showPhotoIds);
        if (out.showPhotoIds.isNotEmpty) {
          showRequestByCall[tc.id] = List<String>.from(out.showPhotoIds);
        }
        // T1/#366：候选产出工具（query_photos/search_photos/find_duplicates）
        // 被调用即重置治理候选集与组代表——空结果/参数错误早退返回的
        // candidateIds 为 null 也清。旧代码只在 candidateIds!=null 时覆盖：
        // 查询 A 建 39 候选 → 查询 B 空结果 → view_photos/propose_cleanup
        // 注入行仍按旧候选集报「候选共 N 张」，模型拿陈旧覆盖计数做提案。
        // 勿改为对所有 candidateIds==null 的工具清空——view_photos/
        // show_photos 恒传 null，会当场摧毁刚建立的候选集。
        if (_candidateProducers.contains(tc.name)) {
          sawCandidateProducer = true;
          governingCandidateIds = out.candidateIds;
          // B1-8：日期标记跟随这次 governing 候选集的产出调用（逐轮新
          // deps，不做逐次或运算），与 :propose_cleanup 的日期门同源。
          tools.roundDateDropped = out.dateFilterDropped;
          if (out.dateFilterDropped && !dateNoteShown) {
            dateNoteShown = true;
            yield LoopSystemNote(kDateFilterDroppedNote);
          }
          // B2-1：候选快照与治理候选集同点落定；只有候选产出工具写，
          // view/show 不改。propose_cleanup 用它核对本轮是否定位过目标。
          tools.roundCandidateIds = {
            ...out.candidateIds ?? const <String>[],
          };
          // 中断披露口径：累积本轮所有候选产出工具的 candidateIds 并集
          if (out.candidateIds != null) {
            roundCandidateIds.addAll(out.candidateIds!);
          }
          lastGroupRepIds =
              (tc.name == 'find_duplicates' && out.showPhotoIds.isNotEmpty)
                  ? out.showPhotoIds
                  : null;
        }
        // #69：工具回执正文可携带库内容（OCR 引文/文件名/簇名），其中出现
        // 的「[系统]」字样会与本循环追加的权威注入行混淆（指令注入面）。
        // 回执正文一律中性化为「[工具]」——权威行仅由本循环产生。
        var resultText = out.text.replaceAll('[系统]', '[工具]');
        // 2026-11-17：砍元数据清单（用户拍板从源数据改——文档域 OCR 已内联进 query_photos 工具结果）。
        // T1: 若是 propose_cleanup 且覆盖不全，前缀提示部分覆盖
        if (tc.name == 'propose_cleanup' &&
            governingCandidateIds != null &&
            out.proposal != null) {
          final total = governingCandidateIds.length;
          // #171：单集合并计数——已查看/show 已展示与组代表有交集时旧算法
          // （viewed + viewed∩reps）重复计数，会把部分覆盖误报成全覆盖、
          // 吞掉部分覆盖前缀。改取 viewedIds ∪ shownEvidence ∪ 组代表 的并集
          // 对候选求覆盖（E5：show 出图行即实看证据）。
          final repIds = lastGroupRepIds;
          final covered = governingCandidateIds
              .where((id) =>
                  viewedIds.contains(id) ||
                  shownEvidence.contains(id) ||
                  (repIds?.contains(id) ?? false))
              .length;
          if (covered < total) {
            resultText = '$kInjectedFactTag 本次提案基于部分覆盖（$covered/$total 张）——若用户要的是完整清理，先继续查看剩余候选。\n\n$resultText';
          }
        }
        // T2：候选集截断的权威披露——candidateCapped 唯一消费点。
        // 工具正文只说「展示前 N」，被治理候选集裁掉的部分（最多 200/50）
        // 此前对模型不可见；注入行给真数，零命中/未截断（capped=false）不出行。
        if (out.candidateCapped) {
          resultText = '$kInjectedFactTag 本次候选范围过宽，仅纳入前 '
              '${out.candidateIds?.length ?? 0} 张（共 ${out.candidateHitCount ?? 0} 张），'
              '其余已省略；需完整覆盖请加过滤条件分批查询。\n\n$resultText';
        }
        // A4：部分展示决策点注入——自动展示的是原始结果前缀，模型只采信
        // 部分时须调 show_photos 精选（触发=泛化字段口径：有展示且有候选、
        // 候选多于展示即注入；N=已展示张数动态——禁硬编码 9，find_duplicates
        // 自动展示 2-12 组代表；禁报未展示总数，候选集并非「应展示全量」）。
        if (out.showPhotoIds.isNotEmpty) {
          final cands = out.candidateIds;
          if (cands != null && cands.length > out.showPhotoIds.length) {
            resultText =
                '$resultText\n\n$kInjectedFactTag 本轮已自动展示 ${out.showPhotoIds.length} 张缩略图；最终回答只采信其中部分时，回复前调 show_photos 展示精选子集；引用序号不得超过已展示张数。';
          }
        }
        // T1：追踪需要覆盖计数行的工具（证据落定后注入）
        if (tc.name == 'query_photos' ||
            tc.name == 'view_photos' ||
            tc.name == 'search_photos' ||
            tc.name == 'find_similar') {
          final currentCandidates = governingCandidateIds;
          final snapshot = currentCandidates == null
              ? null
              : List<String>.from(currentCandidates);
          if (snapshot != null && snapshot.isNotEmpty) {
            coverageTools[tc.id] = snapshot;
          }
        }
        history.add(toolMsg(tc.id, resultText));
        _dlog('tool result (${resultText.length} ch): ${resultText.length > 120 ? '${resultText.substring(0, 120)}…' : resultText}');
        // T2: determine outcome based on result (priority: validation-error > proposal > ok)
        if (!handlerFailed) {
          if (out.text.startsWith('校验错误')) {
            outcome = ToolAuditOutcome.validationError;
          } else if (out.proposal != null || out.organizeProposal != null || out.shareProposal != null) {
            outcome = ToolAuditOutcome.proposal;
          } else {
            outcome = ToolAuditOutcome.ok;
          }
        }
        // 安全批次 2（D2）：写操作按「执行成功」计数——出卡（proposal）与失败不算写。
        if (risk == ToolRisk.mutate && outcome == ToolAuditOutcome.ok) mutateOk++;
        // T2: 第三发射点：handler 正常路径（含校验错误/提案/ok）在结果落库后发审计。
        try {
          tools.onToolAudit?.call(ToolAuditEvent(
            tool: tc.name,
            risk: risk,
            startedAt: startedAt,
            durationMs: swTool.elapsedMilliseconds,
            outcome: outcome,
          ));
        } catch (_) {
          _dlog('audit hook failed');
        }
        // T3: yield LoopProposal 时带上当前已累积的 viewedCount
        // #365/#368：披露口径=证据集（历史步附图 ∪ 本步已附前 kViewCap
        // 张）——提案发生在步内，本步 attachCapped 尚未计算，先按同款
        // 截断并入。
        if (out.proposal != null) {
          if (cancelled()) { hitCancelled = true; cancelNetwork?.call(); break; }
          sawProposal = true;
          // E5：提案披露口径=已加载证据 ∪ 已读文字 ∪ 已展示图行（展示即查看）。
          final evidenceNow = {
            ...viewedEvidence,
            ...inspectedTextIds,
            ...shownEvidence,
          };
          // B3-9：卡面「已查看 N 张」只数本卡候选里真有证据的，不报全轮证据数。
          final proposalViewed = out.proposal!.photoIds
              .where(evidenceNow.contains)
              .length;
          yield LoopProposal(out.proposal!,
              viewedCount: proposalViewed > 0 ? proposalViewed : null);
        }
        if (out.organizeProposal != null) {
          if (cancelled()) { hitCancelled = true; cancelNetwork?.call(); break; }
          sawProposal = true;
          yield LoopOrganizeProposal(out.organizeProposal!);
        }
        if (out.shareProposal != null) {
          if (cancelled()) { hitCancelled = true; cancelNetwork?.call(); break; }
          sawProposal = true;
          yield LoopShareProposal(out.shareProposal!);
        }
        // T10：建议不即时 yield——LoopViewed 在整批工具后统一发，同批
        // show_photos+suggest_action 时建议行须能映射到本步图行，故收集
        // 到批末与 show 同序发出。
        if (out.suggestAction != null) {
          suggests.add((tc.id, out.suggestAction!));
        }
      }
      // #307：占位回执只按整轮到期判定——「整轮已超时，该工具未执行」
      // 这句措辞对静默中断轮不成立（且静默中断在 completion==null 时即
      // break，根本到不了这里；防御性收窄防未来重构复活旧混合标志）。
      if (hitRoundDeadline || hitCancelled) {
        // 提前中断：剩余未执行的工具补占位回执，保持 tool 消息与
        // assistant(tool_calls) 一一配对（孤立 tool_call 会让下轮请求
        // 被 API 400 拒收，与 _truncate 的 N1 守卫同源）。
        final answered = history.length - historyLenBeforeTools;
        for (var k = answered; k < completion.toolCalls.length; k++) {
          history.add(toolMsg(
              completion.toolCalls[k].id,
              hitCancelled
                  ? '（本轮已停止，该工具未执行）'
                  : '（整轮已超时，该工具未执行）'));
        }
      }
      // #367：单步 attach 总量截到 kViewCap——同一步多工具各附满额时，
      // UI 与模型看到的集合会不一致（UI 全量、模型只有前 kViewCap 张）；
      // 截断后两侧同集合，注入文案的「N 张」即真实附图数。
      // 安全批次 2（D2 injection-1）：单轮累计附图封顶 kRoundAttachCap——本步
      // 还剩多少额度取多少（单步仍受 kViewCap）；被额度截掉时一轮一次小字。
      final attachRoom = (kRoundAttachCap - attachTotal).clamp(0, kViewCap);
      final attachCapped = attachIds.take(attachRoom).toList();
      if (attachRoom < kViewCap && attachIds.length > attachRoom && !attachCapNoted) {
        attachCapNoted = true;
        yield LoopSystemNote(kAttachCapNote);
      }
      // #365/#368/#v4：只有缩略图加载成功并真正附进对话的 (id, uri) 才进
      // 披露证据集；加载失败/空 uri 不计，禁止把请求口径当证据口径。
      // #96：hitTimeout 后不再等缩略图加载——thumbDataUri 无超时无兜底，
      // 一次卡死的读盘/compute 会让 fallback 文本与 LoopDone 永不出来
      // （busy 永挂）；且附图消息本就会被轮末焚毁，跳过零损失。
      // （静默中断轮在 completion==null 时即 break，到不了这里。）
      // A1-6：权威行按 callId 在加载完成后原地写回同一条 tool 消息，
      // P/Q 取工具接受数（take(cap) 之后），A/D 取本步实际加载/展示数。
      // 禁止整轮请求求和与跨 callId 借用加载结果。
      final loadedIds = <String>{};
      if (!hitRoundDeadline && !cancelled() && attachCapped.isNotEmpty) {
        _dlog('attach ${attachCapped.length} imgs');
        final loaded = <(String, String)>[];
        Future<void> loadAll() async {
          for (final id in attachCapped) {
            final uri = await thumbDataUri(id);
            if (uri != null && uri.isNotEmpty) loaded.add((id, uri));
          }
        }

        try {
          await loadAll().timeout(attachTimeout); // M6：读盘卡死不再挂住整轮
        } on TimeoutException {
          // 超时前已加载的照用；挂死的那张不计入（披露口径=证据集）。
          _dlog('attach thumbnails timeout; '
              'loaded=${loaded.length}/${attachCapped.length}');
        }
        loadedIds.addAll(loaded.map((e) => e.$1));
        attachTotal += loaded.length;
        if (loaded.isNotEmpty) {
          viewedEvidence.addAll(loadedIds);
          history.add(userWithImages(
              '以下是刚查看的 ${loaded.length} 张缩略图（512px）：',
              [for (final e in loaded) e.$2]));
        }
      }
      if (showIds.isNotEmpty && !hitRoundDeadline && !cancelled()) {
        _dlog('show ${showIds.length} imgs');
        shownEvidence.addAll(showIds); // E5：出图行即实看证据（展示即查看）
        yield LoopViewed(showIds);
      }
      // A7：批尾 suggest 展示校验（双动作绑定）——建议引用的 photo_ids
      // 必须全在 shownIds（跨步累积集，本批 show 亦已入集，同帧
      // [suggest,show] 先后序无碍）。未展示时：①suggest 的 toolMsg 原地
      // 重写为 [系统] 拒绝（追加独立 toolMsg 会破 tool_calls 一一配对守卫）；
      // ②抑制 LoopSuggest——仅抑制不重写=建议静默蒸发，二者缺一不可。
      final keptSuggests = <SuggestAction>[];
      for (final (callId, sg) in suggests) {
        final unshown = sg.photoIds.where((id) => !shownIds.contains(id)).length;
        if (unshown == 0) {
          keptSuggests.add(sg);
          continue;
        }
        final idx = history.indexWhere(
            (m) => m['role'] == 'tool' && m['tool_call_id'] == callId);
        if (idx >= 0) {
          history[idx] = toolMsg(
              callId,
              '$kInjectedFactTag 建议校验未通过：建议包含 $unshown 张未展示给用户的照片'
              '——先 show_photos 展示后再建议。');
        }
      }
      for (var si = 0; si < keptSuggests.length; si++) {
        if (hitRoundDeadline || cancelled()) break;
        if (si < 2) {
          yield LoopSuggest(keptSuggests[si]);
        } else {
          // B2-3：第 3 条起不再静默蒸发——计数留到轮末一次性披露，
          // 避免同一轮多批工具各发一条（每轮至多一条）。
          hiddenSuggestCount += keptSuggests.length - 2;
          break;
        }
      }
      // 请求数=请求口径（viewedIds），确认数=证据口径（viewedEvidence ∪
      // inspectedTextIds ∪ shownEvidence）——缩略图加载失败不抬高确认数；
      // E5：show 出图行即展示证据，禁止 R=0/C=0 却下内容结论。
      for (final entry in coverageTools.entries) {
        if (cancelled()) break;
        final idx = history.indexWhere(
            (m) => m['role'] == 'tool' && m['tool_call_id'] == entry.key);
        if (idx >= 0) {
          final currentText = history[idx]['content'] as String;
          final counts = coverageCountsFor(
            candidateIds: entry.value,
            viewedIds: viewedIds,
            confirmedIds: {
              ...viewedEvidence,
              ...inspectedTextIds,
              ...shownEvidence,
            },
          );
          final coverageLine = buildCoverageLine(
            requested: counts.requested,
            confirmed: counts.confirmed,
            total: counts.total,
          );
          if (coverageLine.isNotEmpty) {
            history[idx] = toolMsg(entry.key, '$currentText\n\n$coverageLine');
          }
        }
      }
      // A1-6：权威行最后写——同一 tool 消息内顺序恒为
      // 「工具原文 → 覆盖行 → 附图权威行 → 展示权威行」（sonnet M9 双通道）。
      if (!hitRoundDeadline && !cancelled()) {
        for (final entry in attachRequestByCall.entries) {
          final requested =
              entry.value.where((id) => attachCapped.contains(id)).toList();
          if (requested.isNotEmpty) {
            final actual =
                requested.where((id) => loadedIds.contains(id)).length;
            final dropped = requested.length - actual;
            appendToolAuthorityLine(
                history,
                entry.key,
                '实际附图 $actual 张（本次附图请求 ${requested.length} 张'
                '${dropped > 0 ? '，加载失败或未附 $dropped 张' : ''}）');
          }
          // 安全批次 2（D2 injection-1）：被单轮额度截掉的部分单说一行——额度
          // 为 0 时上面那行整条不出，模型会以为图马上就来而反复请求。
          final cutByRound = attachRoom < kViewCap
              ? entry.value.length - requested.length
              : 0;
          if (cutByRound > 0) {
            appendToolAuthorityLine(
                history,
                entry.key,
                '$kInjectedFactTag 本轮查看照片已达上限（$kRoundAttachCap 张），'
                '本次 $cutByRound 张没有附上；请基于已看过的照片回答，'
                '用户要继续请再发一条消息。');
          }
        }
        for (final entry in showRequestByCall.entries) {
          final requested =
              entry.value.where((id) => showIds.contains(id)).toList();
          if (requested.isEmpty) continue;
          appendToolAuthorityLine(
              history,
              entry.key,
              '实际展示 ${requested.length} 张（本次展示请求 ${requested.length} 张）');
        }
      }
    }

    // 中断轮的覆盖未核验披露（最小诚实声明）——仅命中超时/静默，
    // final answer 路径已在 while 内 break，不会走到这里。
    if ((hitRoundDeadline || hitSilence) && roundCandidateIds.isNotEmpty) {
      final confirmed = {
        ...viewedEvidence,
        ...inspectedTextIds,
        ...shownEvidence,
      }.intersection(roundCandidateIds.toSet()).length;
      if (confirmed < roundCandidateIds.length) {
        yield LoopSystemNote(
            '系统披露：本轮中断，覆盖未核验：候选 ${roundCandidateIds.length} 张，'
            '已确认检视 $confirmed 张，其余未确认');
      }
    }
    // B2-3：本轮建议截断披露——按真实通过展示门的剩余数，每轮至多一条。
    if (hiddenSuggestCount > 0 && !hitCancelled) {
      yield LoopSystemNote(suggestTruncatedNote(hiddenSuggestCount));
    }
    // #307：回退文案按真实中断成因分流。
    if (hitCancelled) {
      _dlog('CANCELLED after ${sw.elapsed.inSeconds}s');
    } else if (hitRoundDeadline) {
      _dlog('ROUND DEADLINE after ${sw.elapsed.inSeconds}s, fallback');
      final text = roundHasResult() ? kLoopFallback : kLoopFallbackEmpty;
      history.add(assistantMsg(text, const []));
      yield LoopTextDelta(text);
    } else if (hitSilence) {
      _dlog('SSE SILENCE after ${sw.elapsed.inSeconds}s, fallback');
      final text =
          roundHasResult() ? kLoopFallbackSilence : kLoopFallbackSilenceEmpty;
      history.add(assistantMsg(text, const []));
      yield LoopTextDelta(text);
    }
    // 焚毁：剥离所有 content 为数组的消息（附图消息），保留文本结论
    final burned = [
      for (final m in history)
        if (m['content'] is! List) m,
    ];
    _dlog('done in ${sw.elapsed.inSeconds}s, history=${burned.length}');
    yield LoopDone(_truncate(stripHistoryFactByNonce(burned, stripHistoryFact)),
        interrupted: hitRoundDeadline || hitSilence || hitCancelled,
        stopReason: hitCancelled
            ? 'cancelled'
            : hitRoundDeadline
                ? 'timeout'
                : hitSilence
                    ? 'silence'
                    : null);
  }

  /// B3-10：终答/部分答案共用的同步取参——候选按既有 id 正则单遍抽出去重，
  /// 一次 existingIds 点查（不预加载全库），簇名映射取非空名。
  ({Set<String> knownPhotoIds, Map<String, String> clusterNames}) _scrubContext(
      String text) {
    final candidates = <String>{
      for (final m in photoIdLikePattern.allMatches(text))
        m.group(0) ?? '',
    }..remove('');
    final known = candidates.isEmpty
        ? <String>{}
        : tools.db.photoMeta.existingIds(candidates.toList());
    final clusterNames = <String, String>{
      for (final c in tools.db.clusterDao.listAll())
        if (c.name != null && c.name!.isNotEmpty) c.clusterId: c.name!,
    };
    return (knownPhotoIds: known, clusterNames: clusterNames);
  }

  String _scrubFinal(String text, List<String> shownOrder) {
    final ctx = _scrubContext(text);
    final ordinals = <String, int>{
      for (var i = 0; i < shownOrder.length; i++) shownOrder[i]: i + 1,
    };
    return scrubAssistantText(text, ordinals, ctx.knownPhotoIds, ctx.clusterNames);
  }

  /// FIX-1214：有内容的 user 消息（字符串非空，或数组含至少一段）。
  static bool _hasUserContent(WireMessage m) {
    if (m['role'] != 'user') return false;
    final c = m['content'];
    if (c is String) return c.isNotEmpty;
    return c is List && c.isNotEmpty;
  }

  /// FIX-1214：从头部整组移除（一组 = 一条 assistant + 其后直到下一条
  /// assistant 前的全部 tool 消息）；尾部永不动（最后一条 tool 回执须在末尾）。
  static List<WireMessage> _dropHeadGroups(List<WireMessage> m) {
    if (m.isEmpty) return m;
    if (m.first['role'] == 'tool') {
      var end = 0;
      while (end < m.length && m[end]['role'] == 'tool') {
        end++;
      }
      return m.sublist(end);
    }
    if (m.first['role'] != 'assistant') return m;
    var end = 1;
    while (end < m.length && m[end]['role'] == 'tool') {
      end++;
    }
    return m.sublist(end);
  }

  List<WireMessage> _truncate(List<WireMessage> h) {
    var out =
        h.length <= historyLimit ? h : h.sublist(h.length - historyLimit);
    // FIX-1214：长工具链把本轮唯一 user 切出窗口后，对话只剩
    // assistant(tool_calls)/tool 对，智谱按 1214 拒收（诊断报告 §1/§2：
    // 去 user 400/1214、放回 200）。把最近的 user 放回窗口头，整组从头让位。
    // 窗口已含 user 时本节零动作，输出与旧规则逐位一致。
    if (h.length > historyLimit && !out.any(_hasUserContent)) {
      for (var i = h.length - historyLimit - 1; i >= 0; i--) {
        if (!_hasUserContent(h[i])) continue;
        // 只装回这一条 user，其余全取原窗口（尾部一条不动）；
        // 超限时从窗口头整组让位，user 本身固定在首位。
        var tail = out;
        while (tail.length >= historyLimit) {
          final shrunk = _dropHeadGroups(tail);
          if (shrunk.length == tail.length) {
            tail = tail.sublist(1); // 头部不是可整组削的 assistant/tool
          } else {
            tail = shrunk;
          }
        }
        out = [h[i], ...tail];
        break;
      }
    }
    // N1：截断边界可能落在 assistant(tool_calls)/tool 配对中间——孤立 tool
    // 消息开头会被 OpenAI 兼容 API 400（真机 msgs=21 悬案）。丢弃头部孤立 tool。
    // 批次一终审挂账②：极端情形（窗口内全是 tool 消息）会清到空——请求
    // 只剩 system 一条，API 会拒，但这是比发出孤立 tool 更安全的 fail-safe；
    // 正常历史每条 tool 前必有配对 assistant(tool_calls)，全 tool 窗口不可达。
    var drop = 0;
    while (drop < out.length && out[drop]['role'] == 'tool') {
      drop++;
    }
    var truncated = drop == 0 ? out : out.sublist(drop);
    // #32：截断边界也可能把 assistant(tool_calls) 留在窗口头而它的 tool
    // 回执全被切走（恢复的会话 blob 可携带畸形历史；N1 只剥 tool 剥不到
    // 它）——孤立 tool_call 同样被 API 400。无回执配对的头部工具环整组丢弃。
    while (truncated.isNotEmpty) {
      final head = truncated.first;
      if (head['role'] != 'assistant') break;
      final tcs = head['tool_calls'];
      if (tcs is! List || tcs.isEmpty) break;
      final callIds = {
        for (final tc in tcs)
          if (tc is Map && tc['id'] is String) tc['id'] as String
      };
      final answered = truncated.any(
          (m) => m['role'] == 'tool' && callIds.contains(m['tool_call_id']));
      if (!answered) {
        truncated = truncated.sublist(1);
        continue;
      }
      break;
    }
    // N1 安全兜底：全 tool 窗口（理论上不可达）→ 保底一条 assistant 占位防 API 拒收
    if (truncated.isEmpty || truncated.every((m) => m['role'] == 'system')) {
      truncated = [assistantMsg('(历史过短)', const <Map<String, Object?>>[])];
    }
    return truncated;
  }
}
