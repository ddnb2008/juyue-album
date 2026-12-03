/// 助手会话控制器（spec §3.5）：会话持久化（agent_session 表，批次五
/// T23-T26：多会话切换 + 30MB 硬边界 + 自动命名），驱动 AgentLoop 并把
/// 事件映射为 UI 条目；确认卡执行/撤销直连软删。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:photo_manager/photo_manager.dart';

import '../../core/config/app_config.dart';
import '../../core/db/agent_session_dao.dart' show AgentSessionRow;
import '../../core/db/app_database.dart';
import '../../core/db/face_dao.dart' show PersonRow;
import '../../core/platform/share_channel.dart' as share_chan show shareImages;
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/llm/agent_client.dart';
import '../scan/ingest_controller.dart'
    show
        appDatabaseProvider,
        libraryVersionProvider,
        ingestControllerProvider,
        IngestPhase,
        IngestState;
import '../pipeline/pipeline_controller.dart'
    show pipelineControllerProvider, PipelinePhase, PipelineState;
import '../local_mode/active_mode.dart';
import '../local_mode/local_retrieval_factory.dart';
import '../search/search_service.dart';
import '../search/time_query.dart' show TimeWindow;
import '../dedup/dedup_service.dart' show cancelDedupScan;
import 'agent_loop.dart';
import 'agent_tools.dart';
import 'tool_impl_search.dart' show V21SearchAdapter;

/// 会话存储总量硬边界（拍板③：30MB，字节口径，S7 改 CAST(data AS BLOB)）。
const int kSessionStoreCap = 30 * 1024 * 1024;

/// m15（安全批次 2 S12）：回合检查点写入失败时对话内的小字披露；
/// 轮末保存成功即撤掉。
const String kCheckpointFailedNote = '存储异常：这一轮的对话可能没有保存到本机';

/// M7（安全批次 2 S7）：单会话条数上限——超出只留最近 kSessionEntryCap 条，
/// 顶部一行固定说明；本轮新气泡永不被裁（见 trimSessionEntries）。
const int kSessionEntryCap = 300;
const String kSessionTrimmedNote = '更早的对话已收起（会话过长，只保留最近的内容）';

/// M7（安全批次 2）：会话过长时只留最近 kSessionEntryCap 条，顶部一行固定说明
/// 替换旧的同句说明；preCount 同步平移，本轮新气泡永不被裁。
(List<ChatEntry>, int) trimSessionEntries(List<ChatEntry> entries, int preCount) {
  final body = [for (final e in entries) if (!_isTrimNote(e)) e];
  final noteRemoved = entries.length - body.length;
  final shifted = max(0, preCount - noteRemoved);
  if (body.length <= kSessionEntryCap) return (entries, preCount);
  final dropped = body.length - kSessionEntryCap;
  return (
    [SystemNoteEntry(kSessionTrimmedNote), ...body.sublist(dropped)],
    max(1, shifted - dropped) + 1,
  );
}

// shifted - dropped = 裁剪后列表里来自旧会话的消息数；+1 = 顶部说明行占位
bool _isTrimNote(ChatEntry e) =>
    e is SystemNoteEntry && e.text == kSessionTrimmedNote;

/// 安全批次 2（D2(b)）：轮末披露本轮真改了几处库——被预算拒绝的调用不算。
String kTurnWritesNote(int n) => '本轮执行了 $n 项修改操作';

/// 写工具审计行（纯函数）。null=不记：非写工具，或被单轮预算拒绝——
/// handler 根本没执行，既不算成功也不算失败。
String? auditLineFor(ToolAuditEvent e) {
  if (e.risk != ToolRisk.mutate ||
      e.outcome == ToolAuditOutcome.budgetRefused) {
    return null;
  }
  final ok = e.outcome == ToolAuditOutcome.ok ||
      e.outcome == ToolAuditOutcome.proposal;
  return '工具执行：${e.toolName ?? e.tool} ${ok ? '成功' : '失败'}';
}

/// #299：设备日志只在 debug 构建输出——Flutter 的 debugPrint 在 release
/// 不剥（foundation 行为），而这里的日志内嵌 photo_id、异常原文与堆栈
/// （库标识/路径结构）。debug 输出与原 debugPrint 逐字节一致。
void _dlog(String msg) {
  if (kDebugMode) debugPrint(msg);
}

enum CardPhase { pending, executed, undone, ignored, failed, closed }

sealed class ChatEntry {
  Map<String, Object?> toJson();
}

class UserBubble extends ChatEntry {
  UserBubble(this.text, {this.refNonce});
  final String text;

  /// B2-2：编辑/重试回溯原图参照用的一次性 nonce（只存 nonce，不存裸 id）。
  final String? refNonce;

  @override
  Map<String, Object?> toJson() => {
        't': 'u',
        'text': text,
        if (refNonce != null) 'rn': refNonce,
      };
}

class AssistantBubble extends ChatEntry {
  AssistantBubble(this.text);
  final String text;
  @override
  Map<String, Object?> toJson() => {'t': 'a', 'text': text};
}

class StatusPill extends ChatEntry {
  StatusPill(this.label, {this.step, this.elapsedSec});
  final String label;
  final int? step;       // 'st'
  final int? elapsedSec; // 'el'
  @override
  Map<String, Object?> toJson() => {
        't': 's',
        'label': label,
        if (step != null) 'st': step,
        if (elapsedSec != null) 'el': elapsedSec,
      };
}

class ImagesRow extends ChatEntry {
  ImagesRow(this.photoIds);
  final List<String> photoIds;
  @override
  Map<String, Object?> toJson() => {'t': 'v', 'ids': photoIds};
}

class ConfirmCard extends ChatEntry {
  ConfirmCard(this.proposal, this.phase, {this.selIds, this.executedIds, this.viewedCount});
  final CleanupProposal proposal;
  final CardPhase phase;

  /// 复核网格勾选子集（pending 期记忆用户挑选；null=未挑选=全量语义，
  /// 空列表=全不选。持久化进会话 blob，重启/切会话后回填网格初值）。
  final List<String>? selIds;

  /// 本次真正被这张卡软删的子集（executed 期记录，供卡面显示张数与撤销）；
  /// 撤销只恢复 executedIds；旧 blob 无 ex 时回退整卡。
  final List<String>? executedIds;

  /// 本轮已查看照片数（运行时数据，不持久化）。
  final int? viewedCount;

  @override
  Map<String, Object?> toJson() => {
        't': 'c',
        'proposal': {
          'id': proposal.id,
          'photo_ids': proposal.photoIds,
          'reason': proposal.reason,
          if (proposal.keepIds.isNotEmpty) 'keep_ids': proposal.keepIds,
          if (proposal.keepReasons.isNotEmpty)
            'keep_reasons': proposal.keepReasons,
          if (proposal.metadataPreview.isNotEmpty)
            'meta_preview': proposal.metadataPreview,
        },
        'phase': phase.name,
        if (selIds != null) 'sel': selIds,
        if (executedIds != null) 'ex': executedIds,
        // viewedCount 不入 toJson（运行时数据，重载后不显示）
      };
}

class OrganizeCard extends ChatEntry {
  OrganizeCard(this.proposal, this.phase);
  final OrganizeProposal proposal;
  final CardPhase phase;
  @override
  Map<String, Object?> toJson() => {
        't': 'o',
        'a': proposal.action,
        'id': proposal.id,
        'summary': proposal.summary,
        if (proposal.targetCid != null) 'cid': proposal.targetCid,
        if (proposal.targetName != null) 'tn': proposal.targetName,
        'srcs': [
          for (final s in proposal.sources) [s.$1, s.$2]
        ],
        if (proposal.oldName != null) 'on': proposal.oldName,
        if (proposal.oldNameSrc != null) 'osrc': proposal.oldNameSrc,
        if (proposal.albumId != null) 'aid': proposal.albumId,
        if (proposal.newName != null) 'nn': proposal.newName,
        if (proposal.targetPersonId != null) 'tpid': proposal.targetPersonId,
        if (proposal.splitPhotoIds != null) 'spids': proposal.splitPhotoIds,
        if (proposal.anchorMemberIds != null) 'am': proposal.anchorMemberIds,
        'ph': phase.name,
      };
}

class ShareCard extends ChatEntry {
  ShareCard(this.proposal, this.phase,
      {this.thumbFallback = 0, this.skipped = 0});
  final ShareProposal proposal;
  final CardPhase phase;

  /// 执行回执（B3 U1）：原图不可用改缩略图/彻底跳过的张数。执行时才知，
  /// 持久化进 blob（M2：卡面措辞「已调起分享面板」≠已发送）。
  final int thumbFallback;
  final int skipped;
  @override
  Map<String, Object?> toJson() => {
        't': 'sh',
        'id': proposal.id,
        'ids': proposal.photoIds,
        'mode': proposal.mode,
        'ph': phase.name,
        'fb': thumbFallback,
        'sk': skipped,
      };
}

/// T-B2：候选消歧卡——只携带合成 id 分组与相位；问题文案在控制器侧中文常量。
class DisambigCard extends ChatEntry {
  DisambigCard(this.groups, this.phase);
  final List<List<String>> groups;
  final CardPhase phase;
  @override
  Map<String, Object?> toJson() => {
        't': 'dq',
        'g': [for (final g in groups) g],
        'ph': phase.name,
      };
}

/// T-B2：注入事实行的 nonce 前缀（进程内随机，非库内容）。
String newDisambigFactNonce() {
  final rnd = Random();
  final hex = rnd.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
  return 'SYNTH-DQ-$hex-${DateTime.now().microsecondsSinceEpoch}';
}

/// T-B2：中性用户措辞的选组事实行（无 [系统] 权威前缀）。
String disambigFactText(int groupIndex, List<String> ids, String nonce) =>
    '用户从候选中选择了第 $groupIndex 组，照片 ${ids.join(' ')} $nonce';

/// B2-3：建议行采纳时注入的一次性事实行。id 只走 wire（不进 entries/blob/
/// 日志），由模型据此调 organize(create_album/add_to_album) 真正建册。
String suggestFactText(String albumName, List<String> ids, String nonce) =>
    '用户采纳建议：把照片 ${ids.join(' ')} 合并成相册「$albumName」，'
    '请调 organize(create_album/add_to_album) 执行 $nonce';

/// T-B2：按 nonce 精确剥离事实行（与 loop 侧同款纯函数口径）。
List<WireMessage> stripDisambigFact(
        List<WireMessage> history, String? nonce) =>
    stripHistoryFactByNonce(history, nonce);

/// 交付前窄化：折叠行的原因披露文案（自解释为何出现，中文一行）。
const String kDisambigReason =
    '有几批候选我没实际看过，若答非所问请点选这批';

/// 详情页「找相似」跨 tab 参照：注入事实文案（中文，含裸 id 供模型核对）。
/// 复用 sendWithInjectedFacts 通道——fact 只在本次 loop 的首条 wire 可见，
/// LoopDone 前按 nonce 剥离，不落 state.entries/blob。
String referenceFactText(String photoId, String nonce) =>
    '当前参照照片 $photoId SYNTH-REF-$nonce';

/// 会话内「这张/找相似的」隐式参照：只在最近一轮确实展示过 ImagesRow 时，
/// 才把该行首张照片作为参照 id；没有图行/图行空 → null（保持现有校验错误）。
/// 从 entries（会话状态，已序列化）派生，零新增全局状态，切会话天然隔离。
String? implicitReferenceId(
    List<ChatEntry> entries, String userText) {
  if (!_refFuzzy.hasMatch(userText)) return null;
  for (final e in entries.reversed) {
    if (e is ImagesRow) {
      return e.photoIds.isEmpty ? null : e.photoIds.first;
    }
  }
  return null;
}

final RegExp _refFuzzy = RegExp(r'这[张幅]|这张图|这张照片|这个图');

/// 从注入事实解析参照 id：事实文案 = 「当前参照照片 `id` `nonce`」，
/// nonce 自描述无空格且与库 id 同形，按空白切取第二段即可；只接受
/// 我们发出的事实形态，其他注入（选组行）恒返回 null。
String? _extractRefFromFact(String facts) {
  final m = RegExp(r'^当前参照照片 (\S+) SYNTH-REF-').firstMatch(facts);
  return m?.group(1);
}

/// T-B2：设备探针参数解析——g1:ids|g2:ids|g3:ids；组序标签白名单，
/// 缺段/重复/非法标签/空组一律 null（零卡片）。
List<List<String>>? parseDisambigProbeGroups(String raw) {
  final groups = <List<String>>[];
  final labels = <String>[];
  for (final seg in raw.split('|')) {
    if (seg.trim().isEmpty) continue;
    final i = seg.indexOf(':');
    if (i <= 0) return null;
    labels.add(seg.substring(0, i).trim());
    groups.add([
      for (final id in seg.substring(i + 1).split(','))
        if (id.trim().isNotEmpty) id.trim(),
    ]);
  }
  if (groups.isEmpty || groups.length > 3) return null;
  for (var k = 0; k < labels.length; k++) {
    if (labels[k] != 'g${k + 1}' || groups[k].isEmpty) return null;
  }
  return groups;
}

/// suggest_action 建议小字行（T10）：控制器在事件到达时把 photoIds 解析成
/// 用户可读引用（「上面第 N 张」序号或「日期+内容」回退）后落整行文案；
/// 渲染层零 DB 依赖，重载/旧会话恢复直接出同一行。B2-3：ids/album 随行
/// 持久化，仅供点击时注入一次性事实；旧 blob 缺键只读不可点。
class SuggestActionEntry extends ChatEntry {
  SuggestActionEntry(this.line, {this.photoIds = const [], this.albumName = ''});
  final String line;

  /// 采纳时注入 wire 的原始照片 id（永不进正文字面）。
  final List<String> photoIds;

  /// 采纳时建册的相册名。
  final String albumName;
  @override
  Map<String, Object?> toJson() => {
        't': 'sa',
        'line': line,
        'ids': photoIds,
        'album': albumName,
      };
}

/// 系统小字行（v4 viewgate）：强制提醒/覆盖披露/中断披露独立成条，
/// 不拼进助手正文；跟随本轮会话 blob 持久化（busy-kill 丢行属已知残差）。
class SystemNoteEntry extends ChatEntry {
  SystemNoteEntry(this.text);
  final String text;
  @override
  Map<String, Object?> toJson() => {'t': 'sys', 'text': text};
}

/// 回合检查点：写进同一 agent_session.data 的 `turn` 键，回合开始时落库，
/// 正常终态由 _persist 整份覆写抹掉。不存用户原文（entries 里的 UserBubble
/// 已是同一问题），factSummary 只存脱敏摘要。
class _TurnCheckpoint {
  const _TurnCheckpoint({
    required this.entries,
    required this.history,
    required this.preCount,
    this.factSummary,
    required this.auditLines,
  });

  final List<ChatEntry> entries;
  final List<WireMessage> history;
  final int preCount;
  final String? factSummary;
  final List<String> auditLines;

  Map<String, Object?> toJson() => {
        'entries': [for (final e in entries) e.toJson()],
        'history': history,
        'preCount': preCount,
        'factSummary': factSummary,
        'auditLines': auditLines,
      };

  static _TurnCheckpoint? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      final rawEntries = raw['entries'];
      final rawHistory = raw['history'];
      if (rawEntries is! List || rawHistory is! List) return null;
      final entries = [
        for (final r in rawEntries)
          if (r is Map) chatEntryFromJson(r.cast<String, dynamic>()),
      ].whereType<ChatEntry>().toList();
      final history = [
        for (final m in rawHistory)
          if (AssistantController._wireShapeOk(m))
            (m as Map).cast<String, Object?>(),
      ];
      final pc = raw['preCount'];
      final fs = raw['factSummary'];
      final al = raw['auditLines'];
      return _TurnCheckpoint(
        entries: entries,
        history: history,
        preCount: pc is int ? pc : 0,
        factSummary: fs is String ? fs : null,
        auditLines: al is List ? [for (final x in al) if (x is String) x] : const [],
      );
    } catch (_) {
      return null;
    }
  }
}

const String kRecoveredInterruptedNote = '上一轮未完成，可重新提问，或长按上方问题编辑重发';

/// A1-5：中断轮唯一终态说明真源（A2-2 取消轮沿用本常量，禁另写第二句）。
const String kInterruptedFinalNote = '本轮已中断，以上结果未经完整核验';

/// B3-7：旧消歧卡因新一轮消息/恢复而过期时的唯一披露文案。
const String kDisambigExpiredNote = '上一条候选选择已过期，请重新提问';

/// B3-12：云端会话命名失败、退回首句占位时的一次性披露。
const String kSessionNameFallbackNote = '会话名暂用首句，稍后可在会话列表改名';

/// B2-4：撤销入口仍在的已执行卡——清理确认卡 + 改名/移出相册整理卡。
/// merge/delete_album/split_person 明示不可撤，undone/failed/closed 不算。
bool isExecutedUndoableCard(ChatEntry e) =>
    (e is ConfirmCard && e.phase == CardPhase.executed) ||
    (e is OrganizeCard &&
        e.phase == CardPhase.executed &&
        (e.proposal.action == 'rename' ||
            e.proposal.action == 'remove_from_album'));

/// entry 反序列化（T23）：未知类型/缺字段返回 null（前向兼容——旧版本
/// blob 里未来新增的条目类型直接跳过，不炸整会话）。
ChatEntry? chatEntryFromJson(Map<String, dynamic> j) {
  switch (j['t']) {
    case 'u':
      return j['text'] is String
          ? UserBubble(j['text'] as String,
              refNonce: j['rn'] is String ? j['rn'] as String : null)
          : null;
    case 'a':
      return j['text'] is String
          ? AssistantBubble(j['text'] as String)
          : null;
    case 's':
      return j['label'] is String
          ? StatusPill(j['label'] as String,
              step: j['st'] is int ? j['st'] as int : null,
              elapsedSec: j['el'] is int ? j['el'] as int : null)
          : null;
    case 'v':
      final ids = j['ids'];
      return ids is List
          ? ImagesRow([for (final x in ids) if (x is String) x])
          : null;
    case 'c':
      final p = j['proposal'];
      final ph = j['phase'];
      if (p is! Map || ph is! String) return null;
      final ids = p['photo_ids'];
      final reason = p['reason'];
      final pid = p['id'];
      final phase = CardPhase.values
          .where((v) => v.name == ph)
          .firstOrNull; // 前向：新相位名旧版不识 → null 跳过
      if (ids is! List || reason is! String || phase == null) return null;
      List<String>? optIds(Object? v) =>
          v is List ? [for (final x in v) if (x is String) x] : null;
      List<String> readKeepIds(Object? v) =>
          v is List ? [for (final x in v) if (x is String) x] : const <String>[];
      Map<String, String> readKeepReasons(Object? v) {
        if (v is! Map) return const <String, String>{};
        final out = <String, String>{};
        for (final entry in v.entries) {
          if (entry.key is String && entry.value is String) {
            out[entry.key as String] = entry.value as String;
          }
        }
        return out;
      }

      return ConfirmCard(
          CleanupProposal(
              [for (final x in ids) if (x is String) x], reason,
              id: pid is String ? pid : '',
              keepIds: readKeepIds(p['keep_ids']),
              keepReasons: readKeepReasons(p['keep_reasons']),
              metadataPreview:
                  p['meta_preview'] is String ? p['meta_preview'] as String : ''),
          phase,
          selIds: optIds(j['sel']),
          executedIds: optIds(j['ex']));
    case 'o':
      List<(String, String)> srcs(Object? v) => v is List
          ? [
              for (final e in v)
                if (e is List && e.length == 2 && e[0] is String && e[1] is String)
                  (e[0] as String, e[1] as String)
            ]
          : const [];
      final phase = CardPhase.values
          .where((p) => p.name == j['ph'])
          .firstOrNull;
      if (phase == null) return null;
      return OrganizeCard(
          OrganizeProposal(
              id: j['id'] is String ? j['id'] as String : '',
              action: j['a'] is String ? j['a'] as String : '',
              summary: j['summary'] is String ? j['summary'] as String : '',
              targetCid: j['cid'] is String ? j['cid'] as String : null,
              targetName: j['tn'] is String ? j['tn'] as String : null,
              sources: srcs(j['srcs']),
              oldName: j['on'] is String ? j['on'] as String : null,
              oldNameSrc: j['osrc'] is String ? j['osrc'] as String : null,
              albumId: j['aid'] is String ? j['aid'] as String : null,
              newName: j['nn'] is String ? j['nn'] as String : null,
              targetPersonId: j['tpid'] is String ? j['tpid'] as String : null,
              splitPhotoIds: j['spids'] is List
                  ? [for (final e in j['spids'] as List) if (e is String) e]
                  : null,
              anchorMemberIds: j['am'] is List
                  ? [for (final e in j['am'] as List) if (e is String) e]
                  : null),
          phase);
    case 'sh':
      final ids = j['ids'];
      final phase = CardPhase.values
          .where((p) => p.name == j['ph'])
          .firstOrNull; // 前向：新相位名旧版不识 → null 跳过
      if (ids is! List || phase == null) return null;
      return ShareCard(
          ShareProposal(
              id: j['id'] is String ? j['id'] as String : '',
              photoIds: [for (final x in ids) if (x is String) x],
              mode: j['mode'] is String ? j['mode'] as String : 'original'),
          phase,
          thumbFallback: j['fb'] is int ? j['fb'] as int : 0,
          skipped: j['sk'] is int ? j['sk'] as int : 0);
    case 'dq':
      final rawGroups = j['g'];
      final phase = CardPhase.values
          .where((p) => p.name == j['ph'])
          .firstOrNull;
      if (rawGroups is! List || phase == null) return null;
      final groups = <List<String>>[];
      for (final g in rawGroups) {
        if (g is! List) return null;
        groups.add([for (final x in g) if (x is String) x]);
      }
      return DisambigCard(groups, phase);
    case 'sa':
      if (j['line'] is! String) return null;
      final ids = j['ids'];
      final album = j['album'];
      return SuggestActionEntry(
        j['line'] as String,
        // 旧行缺键（或字段坏）→ 空 ids → 渲染层只读不可点。
        photoIds: ids is List
            ? [for (final x in ids) if (x is String) x]
            : const [],
        albumName: album is String ? album : '',
      );
    case 'sys':
      return j['text'] is String
          ? SystemNoteEntry(j['text'] as String)
          : null;
  }
  return null;
}

/// T10 纯函数：photoIds 对最近一条图行做 1-based 序号映射（守则7「上面
/// 第 N 张」口径）；无图行或任一 id 未命中返回 null——整条退「日期+内容」
/// 回退，不做混合态（混合引用读起来断裂）。
List<int>? suggestRowIndices(List<String> photoIds, ImagesRow? row) {
  if (row == null || row.photoIds.isEmpty) return null;
  final out = <int>[];
  for (final id in photoIds) {
    final i = row.photoIds.indexOf(id);
    if (i < 0) return null;
    out.add(i + 1);
  }
  return out;
}

/// T10 纯函数：序号集合 → 「上面第 2 张」/「上面第 2-4 张」（连续段）/
/// 「上面第 2、5 张」（离散段并列）。
String fmtSuggestIndices(List<int> idx) {
  final sorted = [...idx.toSet()]..sort();
  final parts = <String>[];
  var start = sorted.first;
  var prev = start;
  for (final n in sorted.skip(1)) {
    if (n == prev + 1) {
      prev = n;
      continue;
    }
    parts.add(start == prev ? '$start' : '$start-$prev');
    start = n;
    prev = n;
  }
  parts.add(start == prev ? '$start' : '$start-$prev');
  return '上面第 ${parts.join('、')} 张';
}

/// T10：建议小字行组装（渲染层直接出整行；数字走 numeralSpans 槽）。
String buildSuggestLine(
        {required String refLabel,
        required String albumName,
        required String reason}) =>
    '可把$refLabel合并成相册『$albumName』 · $reason';

class AssistantState {
  const AssistantState({
    this.entries = const [],
    this.busy = false,
    this.history = const [],
    this.activeSessionId = '',
    this.title = '新会话',
    this.sessions = const [],
    this.evictedSessions = 0,
  });
  final List<ChatEntry> entries;
  final bool busy;
  final List<WireMessage> history;

  /// 当前会话 id（T24；空串=禁用态 controller 未 bootstrap）。
  final String activeSessionId;

  /// 会话标题（自动命名/改名后的展示名）。
  final String title;

  /// 会话列表摘要（updated_at 倒序；id/title/updatedAt）。
  final List<AgentSessionRow> sessions;

  /// 30MB 淘汰一次性信号（UI toast 后清零；0=无事件）。
  final int evictedSessions;
}

/// 忽略指纹键（K3 起公开）：提案 photoIds 排序后拼 '|理由'，sha1 前 8 位。
/// 理由原值参与哈希（不截断）；不同理由的同组照片互不屏蔽。卡面据此查
/// 屏蔽记录是否还在——「撤销忽略」只在记录存在时可点，点过之后（或恢复出
/// 的会话里记录已被删）置灰。空 photoIds 返回空串（调用方各自守卫）。
String ignoredFingerprintKey(CleanupProposal p) {
  if (p.photoIds.isEmpty) return '';
  final sorted = List<String>.from(p.photoIds)..sort();
  final hashBytes = sha1.convert(utf8.encode('${sorted.join(',')}|${p.reason}'));
  return 'ignored:${hashBytes.toString().substring(0, 8)}';
}

/// B3-8：旧键（纯 photoIds 哈希）仅供迁移期清理——撤销/重开时一并删，
/// 防止旧记录继续屏蔽新理由的提案。
String _legacyIgnoredFingerprintKey(CleanupProposal p) {
  if (p.photoIds.isEmpty) return '';
  final sorted = List<String>.from(p.photoIds)..sort();
  final hashBytes = sha1.convert(utf8.encode(sorted.join(',')));
  return 'ignored:${hashBytes.toString().substring(0, 8)}';
}

/// B1-1：从权威状态源现算库状态事实（纯函数，count 每次现读）。优先级
/// 写死：入库中 > 对账中 unavailable > 库空 > 已入库。reader 抛错走旧路径。
@visibleForTesting
LibraryStateFact? libraryStateFact(
    AppDatabase db, IngestState? ingest, PipelineState? pipeline) {
  if (ingest == null && pipeline == null) return null;
  final count = db.photoMeta.count();
  final ingesting = (ingest != null &&
          (ingest.phase == IngestPhase.scanning || ingest.syncing)) ||
      (pipeline != null && pipeline.phase == PipelinePhase.running);
  final readiness = ingesting
      ? LibraryReadiness.ingesting
      : (ingest != null && ingest.reconciled == false)
          ? LibraryReadiness.unavailable
          : count == 0
              ? LibraryReadiness.empty
              : LibraryReadiness.settled;
  return LibraryStateFact(
    readiness: readiness,
    livePhotos: count,
    ingestPhase: ingest?.phase.name,
    syncing: ingest?.syncing == true,
    pipelinePhase: pipeline?.phase.name,
    stage: pipeline?.stage ?? '',
  );
}

/// forTest 默认命名等待：返回 null 表示跳过等待，不引入额外事件帧。
Future<void>? _noNamingWait(Duration _) => null;

class AssistantController extends StateNotifier<AssistantState> {
  AssistantController._(
    this._db,
    AgentChannel channel,
    this._makeDeps, {
    AgentChannel? nameChannel,
    this.namingSleep = Future.delayed,
    this.thumb,
    Future<bool> Function(List<String> paths)? shareImagesFn,
    this.onLibraryWrite,
    this.debugLoopEvents,
    this.libraryStateReader,
  })  : _channel = channel,
        _nameChannel = nameChannel ?? channel,
        shareImages = shareImagesFn ?? share_chan.shareImages,
        super(const AssistantState());

  /// 分享卡执行通道（B3 U1；可注入测试桩，生产=app/share MethodChannel）。
  final Future<bool> Function(List<String> paths) shareImages;

  /// 库写刷新钩（R2-6）：确认卡执行/撤销与整理卡执行/撤销写库成功后回调，
  /// 生产=libraryVersionProvider.bump()（网格即时刷新），可空=不刷新。
  final void Function()? onLibraryWrite;

  /// 生产构造（T9 消费）：db + 真智谱通道 + 512 缩略图加载。
  factory AssistantController(AppDatabase db, AgentChannel channel,
      {Future<String?> Function(String photoId)? thumb,
      void Function()? onLibraryWrite,
      LibraryStateFact? Function()? libraryStateReader}) {
    // 审计闭包在首次工具调用时才触发，self 在 factory 返回前赋值。
    late final AssistantController self;
    final c = AssistantController._(
      db,
      channel,
      makeProdDeps(db,
          onLibraryWrite: onLibraryWrite,
          libraryStateReader: libraryStateReader,
          onToolAudit: (e) => self._recordToolAudit(e)),
      nameChannel: AgentClient.sideChannel(
        // F3：轮末刚被限流时命名延后首发并放长退避，标题占位已可见。
        retryDelays: const [Duration(seconds: 5), Duration(seconds: 20)],
      ),
      thumb: thumb,
      onLibraryWrite: onLibraryWrite,
      libraryStateReader: libraryStateReader,
    );
    self = c;
    return c;
  }

  /// 生产 ToolDeps 闭包（L6 记忆化）：send 每轮重建 ToolDeps（TurnGuard
  /// 是逐轮状态，禁跨轮复用），但 SearchService 按自身契约为长存单例
  /// （search_service.dart #112 注释「本服务是长存单例」）——逐轮重造即
  /// 每轮丢 QueryVecLru 并重造 Dio/V21Runner，故控制器生命周期只建一次。
  @visibleForTesting
  static ToolDeps Function() makeProdDeps(AppDatabase db,
      {void Function()? onLibraryWrite,
      void Function(ToolAuditEvent event)? onToolAudit,
      LibraryStateFact? Function()? libraryStateReader}) {
    V21SearchAdapter? search;
    return () => ToolDeps(
          db: db,
          search: search ??= V21SearchAdapter(SearchService(
            db: db,
            embedder: TongyiEmbeddingClient(),
            ocrEmbKey: AppConfig.defaultTextEmbKey,
            localRunnerFactory: buildLocalRetrievalRunner,
          )),
          onLibraryWrite: onLibraryWrite,
          libraryStateReader: libraryStateReader,
          onToolAudit: (event) {
            _dlog(
                '[agent] audit tool=${event.toolName ?? event.tool} risk=${event.risk.name} ms=${event.durationMs} outcome=${event.outcome.name}');
            onToolAudit?.call(event);
          },
        );
  }

  /// 测试直插构造（brief :19 测试代码调用形态）。
  factory AssistantController.forTest(AppDatabase db, AgentChannel channel,
      {AgentChannel? nameChannel,
      Future<void>? Function(Duration)? namingSleep,
      Future<bool> Function(List<String> paths)? shareImagesFn,
      void Function()? onLibraryWrite,
      ToolDeps Function()? depsFactory,
      Stream<AgentLoopEvent>? debugLoopEvents,
      LibraryStateFact? Function()? libraryStateReader}) {
    return AssistantController._(
      db,
      channel,
      depsFactory ??
          (() => ToolDeps(
              db: db,
              search: _NoSearch(),
              onLibraryWrite: onLibraryWrite,
              libraryStateReader: libraryStateReader)),
      nameChannel: nameChannel,
      // forTest 默认同步完成（不引入新 await 帧）：生产构造才真等 2s。
      namingSleep: namingSleep ?? _noNamingWait,
      shareImagesFn: shareImagesFn,
      onLibraryWrite: onLibraryWrite,
      debugLoopEvents: debugLoopEvents,
      libraryStateReader: libraryStateReader,
    );
  }

  final AppDatabase _db;
  final AgentChannel _channel;

  /// A2-3：本轮唯一停止位——由 cancelRound 置真，四个聊天入口开新一轮时清。
  bool _cancelRequested = false;

  /// A2-3：生效取消次数（测试锁）。非 busy 时 no-op，不计数。
  @visibleForTesting
  int debugCancelRoundCalls = 0;

  /// m15：测试缝——置真后 _writeTurnCheckpoint 必失败（模拟存储故障）。
  @visibleForTesting
  bool debugFailCheckpointWrite = false;
  bool _checkpointWriteFailed = false;
  bool _checkpointNoteShown = false;

  /// A3-2：上一轮 deps 的活跃引用——新一轮入口先作废它，再建新 deps。
  /// 终态不清：下轮入口统一翻转，覆盖所有聊天入口。
  ToolDeps? _activeDeps;

  /// 命名通道（生产：sideChannel 工厂独立 AgentClient；测试可与主链同桩
  /// 或经 forTest(nameChannel:) 分桩）。
  final AgentChannel _nameChannel;
  final Future<void>? Function(Duration) namingSleep;
  final ToolDeps Function() _makeDeps;
  final Future<String?> Function(String photoId)? thumb;

  /// 仅测试注入：替换本轮 AgentLoop 事件源；生产构造不传，路径逐字不变。
  final Stream<AgentLoopEvent>? debugLoopEvents;

  /// B1-1：库状态事实现读者（生产 provider 注入，测试可注入；null=旧路径）。
  final LibraryStateFact? Function()? libraryStateReader;

  /// 测试直插入口（确认卡执行/撤销的单测用）。
  void debugAddConfirmCard(CleanupProposal p) {
    _patch(entries: [
      ...state.entries,
      // T6：与 LoopProposal 建卡路径保持一致——keepIds 非空时 selIds 初始化为待删集
      ConfirmCard(
        p,
        CardPhase.pending,
        selIds: p.keepIds.isNotEmpty
            ? p.photoIds.where((id) => !p.keepIds.contains(id)).toList()
            : null,
      ),
    ]);
  }

  @visibleForTesting
  void debugAddOrganizeCard(OrganizeProposal p) =>
      _patch(entries: [...state.entries, OrganizeCard(p, CardPhase.pending)]);

  /// 测试接缝：暴露当前 ToolDeps 闭包产出（仅用于断言钩子接线，如 T3 审计钩）。
  @visibleForTesting
  ToolDeps debugCurrentDepsForTest() => _makeDeps();

  @visibleForTesting
  void debugAddShareCard(ShareProposal p) =>
      _patch(entries: [...state.entries, ShareCard(p, CardPhase.pending)]);

  @visibleForTesting
  void debugAddAssistantBubble(String text) =>
      _patch(entries: [...state.entries, AssistantBubble(text)]);

  @visibleForTesting
  void debugAddUserBubble(String text) =>
      _patch(entries: [...state.entries, UserBubble(text)]);

  @visibleForTesting
  void debugSetEntries(List<ChatEntry> entries) => _patch(entries: entries);

  @visibleForTesting
  void debugSetBusy(bool busy) => _patch(busy: busy);

  /// 本地档禁用的诚实提示（聊天与会话命名两处出口共用）。
  /// 云端 LLM 不可用即不构造请求：用户文本、工具结果、缩略图、历史
  /// 一律不出端；会话名退回首条用户文本，不另发云端命名请求。
  static const String kLocalChatDisabled =
      '本地模式下助手对话暂不可用：为避免聊天内容上云，请切换到云端模式后重试。';

  /// 聊天/会话命名出口共用的一把门（#75/#77）：模式取持久化档位，
  /// 与 AgentLoop/agent_prompt 同源；本地档恒 zero egress。
  static Future<bool> cloudChatAllowed() async =>
      await ActiveModePrefs.current() == ActiveMode.cloud;

  Future<void> _rejectLocalChat() async {
    // 拒绝是终态：撤掉本轮可能留下的思考气泡，追加一条诚实说明。
    // A2-1 起编辑/重试在入口门被拒时 entries 尚未改写，此处只追加说明。
    _patch(
        entries: [
          ..._dropTrailingPill(state.entries),
          AssistantBubble(kLocalChatDisabled),
        ],
        busy: false);
    // A1-4：拒绝也是终态——busy 已撤，落库让已发生的文本/截断与说明跨重启可见。
    _persist();
  }

  /// A2-1：三入口（编辑/重试/选组）在改写会话之前的唯一模式门。
  /// 读档在飞时由 [_modeCheckInFlight] 挡住并发入口；读档期间切走/释放/
  /// 别的入口已开跑则放弃本次操作（目标会话零改动）。
  bool _modeCheckInFlight = false;

  @visibleForTesting
  int gateReadCount = 0;

  Future<bool> _gateBeforeMutation() async {
    gateReadCount++;
    final sid = state.activeSessionId;
    _modeCheckInFlight = true;
    bool allowed;
    try {
      allowed = await cloudChatAllowed();
    } finally {
      _modeCheckInFlight = false;
    }
    if (!mounted || state.activeSessionId != sid || state.busy) return false;
    if (!allowed) {
      await _rejectLocalChat(); // A1-4：拒绝说明落库；entries 未被改写
      return false;
    }
    return true;
  }

  /// 本回合工具审计行与检查点快照（A1-1/A1-2）：回合开始清空，终态 _persist 清。
  final List<String> _turnAuditLines = [];
  // D2(b)：本轮执行成功的写工具次数（轮末披露「本轮执行了 N 项修改操作」）。
  int _turnMutateOk = 0;
  _TurnCheckpoint? _turnCheckpoint;

  /// 回合开始先把「本轮已有内容」写进同一 blob 的 turn 键：只覆写 turn，
  /// entries/history 原样保留。busy 中 _persist 会早退，故走独立写路。
  /// 写失败只记 debug 日志——检查点是会话资产，不炸当前回合。
  void _writeTurnCheckpoint(_TurnCheckpoint cp) {
    final sid = state.activeSessionId;
    if (sid.isEmpty) return;
    try {
      if (debugFailCheckpointWrite) {
        throw StateError('injected checkpoint failure');
      }
      final row = _db.agentSession.findById(sid);
      Map<String, dynamic> obj;
      final raw = row?.data;
      if (raw == null || raw.isEmpty) {
        obj = {'v': 1, 'entries': <Object?>[], 'history': <Object?>[]};
      } else {
        try {
          obj = (jsonDecode(raw) as Map).cast<String, dynamic>();
        } catch (_) {
          obj = {'v': 1, 'entries': <Object?>[], 'history': <Object?>[]};
        }
      }
      obj['turn'] = cp.toJson();
      final now = DateTime.now().millisecondsSinceEpoch;
      _db.agentSession.save(AgentSessionRow(
        id: sid,
        title: row?.title ?? state.title,
        createdAt: row?.createdAt ?? now,
        updatedAt: now,
        data: jsonEncode(obj),
      ));
      _db.agentSession.evictOverCap(kSessionStoreCap, sid);
    } catch (e) {
      _dlog('[agent] 回合检查点写入失败: $e');
      _checkpointWriteFailed = true;
      if (state.busy) _noteCheckpointFailure();
    }
  }

  /// m15：对话内即时披露（轮首失败时由 _runLoop 在 busy 后补发；一轮只一行）。
  /// 落在末尾状态 pill 之前，保持 pill 仍是最末一条（#174 滚动/落点约定）。
  void _noteCheckpointFailure() {
    if (_checkpointNoteShown) return;
    _checkpointNoteShown = true;
    final cur = state.entries;
    final trailing =
        cur.isNotEmpty && cur.last is StatusPill ? [cur.last] : const <ChatEntry>[];
    _patch(entries: [
      ..._dropTrailingPill(cur),
      SystemNoteEntry(kCheckpointFailedNote),
      ...trailing,
    ]);
  }

  /// B1-7：busy 中卡片动作（执行/撤销/忽略/重开）即时落盘——只替换检查点
  /// 的 entries，history/preCount/factSummary/auditLines 原值保留；主 entries
  /// 与 busy 守卫都不碰，正常 LoopDone 的 _persist 仍整份覆写并清 turn。
  void _writeCardActionCheckpoint(List<ChatEntry> entries) {
    final cp = _turnCheckpoint;
    if (cp == null) return; // 非回合中（空闲点卡）由 _persist 整份落库
    _writeTurnCheckpoint(_TurnCheckpoint(
      entries: entries,
      history: cp.history,
      preCount: cp.preCount,
      factSummary: cp.factSummary,
      auditLines: cp.auditLines,
    ));
  }

  /// 注入事实 → 可持久化摘要：只回报操作类别，绝不回传原文/库内容/id/nonce。
  static String? _safeFactSummary(String? facts) {
    if (facts == null) return null;
    final m = RegExp(r'用户从候选中选择了第 (\d+) 组').firstMatch(facts);
    if (m != null) return '上一轮选了第 ${m.group(1)} 组候选';
    if (facts.contains('SYNTH-REF-')) return '上一轮带着一张参照照片发问';
    // B2-3：采纳注入只走 wire，检查点/blob 只留中性摘要，零 id。
    if (facts.startsWith('用户采纳建议：')) return '上一轮采纳了一条建册建议';
    return null;
  }

  /// 写工具审计只记类别与成功/失败，不记库内容、异常原文或 id。
  void _recordToolAudit(ToolAuditEvent event) {
    if (event.risk == ToolRisk.mutate && event.outcome == ToolAuditOutcome.ok) {
      _turnMutateOk++;
    }
    final line = auditLineFor(event);
    if (line == null) return;
    if (_turnAuditLines.contains(line)) return;
    _turnAuditLines.add(line);
    final cp = _turnCheckpoint;
    if (cp == null) return;
    final updated = _TurnCheckpoint(
      entries: cp.entries,
      history: cp.history,
      preCount: cp.preCount,
      factSummary: cp.factSummary,
      auditLines: List<String>.from(_turnAuditLines),
    );
    _writeTurnCheckpoint(updated);
  }

  @visibleForTesting
  void debugRecordToolAudit(ToolAuditEvent event) => _recordToolAudit(event);

  /// 四个聊天入口共用的同步前缀：先写检查点，再置 busy 与 entries。
  int _beginTurn({
    required String text,
    required List<ChatEntry> entries,
    required List<WireMessage> history,
    required int preCount,
    String? factSummary,
  }) {
    // M7（安全批次 2 S7）：单会话条数上限——超出只留最近 300 条，preCount 平移。
    final (kept, keptPre) = trimSessionEntries(entries, preCount);
    final expired = _expirePendingDisambig(kept);
    _turnAuditLines.clear();
    _turnMutateOk = 0;
    _checkpointWriteFailed = false;
    _checkpointNoteShown = false;
    final cp = _TurnCheckpoint(
      entries: expired,
      history: history,
      preCount: keptPre,
      factSummary: _safeFactSummary(factSummary),
      auditLines: const [],
    );
    _writeTurnCheckpoint(cp);
    _turnCheckpoint = cp;
    _patch(entries: expired, history: history, busy: true);
    return keptPre;
  }

  /// A4：零证据披露行落在最终答案气泡之后，而不是答案上方。
  /// 非答案行（UserBubble/图片/卡片等）之后的 note 保持原位，避免改变
  /// 既有系统披露的语义；只搬「紧跟 AssistantBubble」的那一条。
  List<ChatEntry> _placeSystemNoteAfterAnswer(
      List<ChatEntry> entries, String text) {
    final base = _dropTrailingPill(entries);
    if (base.isEmpty || base.last is! AssistantBubble) {
      return [...base, SystemNoteEntry(text)];
    }
    return [...entries, SystemNoteEntry(text)];
  }

  /// 交付前窄化：新一轮用户消息到达时，存量 pending 消歧卡一律转 ignored
  /// （不再可点、UI 折叠）；兼容既有死轮降级路径，executed/ignored 不动。
  /// B3-7：真正翻卡时追加一句披露；已翻过（含上一次调用刚追加的 note）
  /// 不再叠加——同一轮 send/runLoop/恢复三处调用只出一行。
  List<ChatEntry> _expirePendingDisambig(List<ChatEntry> entries) {
    var changed = false;
    final out = <ChatEntry>[];
    for (final e in entries) {
      if (e is DisambigCard && e.phase == CardPhase.pending) {
        out.add(DisambigCard(e.groups, CardPhase.ignored));
        changed = true;
      } else {
        out.add(e);
      }
    }
    if (!changed || out.any((e) =>
        e is SystemNoteEntry && e.text == kDisambigExpiredNote)) {
      return changed ? out : entries;
    }
    return [...out, SystemNoteEntry(kDisambigExpiredNote)];
  }

  Future<void> send(String text) async {
    if (state.busy || text.trim().isEmpty) return;
    final trimmed = text.trim();
    final preCount = state.entries.length;
    _cancelRequested = false;
    // 同步前缀先写检查点并置 busy=true：busy 守卫（会话切换/双开）不能因
    // 异步模式读取而开天窗。本地档在下面首个 await 后撤掉本轮的思考气泡。
    final turnPre = _beginTurn(
      text: trimmed,
      entries: [
        ...state.entries,
        UserBubble(trimmed),
        StatusPill('正在思考…'),
      ],
      history: state.history,
      preCount: preCount,
    );
    if (!await cloudChatAllowed()) {
      if (!mounted) return;
      await _rejectLocalChat();
      return;
    }
    if (!mounted) return;
    await _runLoop(trimmed, turnPre);
  }

  /// T-B2：选组专用入口——用户气泡只显示干净文案；注入事实作为独立
  /// user 消息只进入本次 loop 的 priorHistory，不落 state.entries/blob。
  Future<void> sendWithInjectedFacts(String displayText, String injectedFacts,
      {String? refNonce}) async {
    // M8（安全批次 2 S6）：与其余三个聊天入口同一把模式门——读档在飞时
    // 第二次发送直接忽略（否则会再读一次档并多跑一轮）；门内含本地档拒绝
    // 与 mounted/会话/busy 复查。
    if (state.busy || _modeCheckInFlight || displayText.trim().isEmpty) return;
    final trimmed = displayText.trim();
    if (!await _gateBeforeMutation()) return;
    await _sendInjectedAfterGate(trimmed, injectedFacts, refNonce: refNonce);
  }

  /// 选组 seam：从翻卡到本函数开头无 await，读档一次完成后不再有窗口。
  Future<void> _sendInjectedAfterGate(String trimmed, String injectedFacts,
      {String? refNonce}) async {
    _cancelRequested = false;
    final preCount = state.entries.length;
    final turnPre = _beginTurn(
      text: trimmed,
      entries: [
        ...state.entries,
        UserBubble(trimmed, refNonce: refNonce),
        StatusPill('正在思考…'),
      ],
      history: state.history,
      preCount: preCount,
      factSummary: injectedFacts,
    );
    if (!mounted) return;
    await _runLoop(trimmed, turnPre, extraUserFacts: injectedFacts);
  }

  /// 详情页跳助手：带参照照片 id 发首轮（注入事实只在 wire 可见，
  /// 不落 entries/blob）。文案由调用方给（如「找相似的」），本方法负责
  /// 生成 nonce 事实并走既有注入通道，零触碰冻结 prompt。
  Future<void> sendWithPhotoReference(String text, String photoId) async {
    final nonce = newDisambigFactNonce();
    _refIdByNonce[nonce] = photoId;
    await sendWithInjectedFacts(text, referenceFactText(photoId, nonce),
        refNonce: nonce);
  }

  /// T-B2：选组动作——仅 pending 且非 busy 放行；调用专用入口恰一次，
  /// 卡片转 executed（与 ShareCard 同语义，点错可再问纠正）。
  Future<void> chooseDisambigGroup(DisambigCard card, int groupIndex) async {
    if (state.busy || _modeCheckInFlight || card.phase != CardPhase.pending) return;
    if (groupIndex < 0 || groupIndex >= card.groups.length) return;
    // A2-1：门在翻卡之前——本地档拒绝时卡保持 pending、零注入、零 streamChat。
    if (!await _gateBeforeMutation()) return;
    // F-05：必须用点选的那张卡——lastOrNull 在多 pending 并存时会注入
    // 最新卡的 ids、却把最新卡标记 executed，点旧卡完全串台。
    // UI adapter 会重建 DisambigCard（groups/phase 同值），故按结构匹配
    // 找到了张卡；多张同构卡并存时只翻第一张 pending，避免串台。
    DisambigCard? target;
    for (final e in state.entries.whereType<DisambigCard>()) {
      if (e.phase != card.phase || e.groups.length != card.groups.length) {
        continue;
      }
      // A2：扁平 ids 会把 [[a,b],[c]] 与 [[a],[b,c]] 认成同一张卡；
      // 逐组比对整段边界，点选的组才注入对应 ids。
      var same = true;
      for (var i = 0; i < card.groups.length; i++) {
        if (!listEquals(e.groups[i], card.groups[i])) {
          same = false;
          break;
        }
      }
      if (same) {
        target = e;
        break;
      }
    }
    if (target == null) return;
    final ids = List<String>.from(target.groups[groupIndex]);
    _patch(entries: [
      for (final e in state.entries)
        if (identical(e, target))
          DisambigCard(target.groups, CardPhase.executed)
        else
          e,
    ]);
    final nonce = newDisambigFactNonce();
    // 已过模式门：直接走无 await 的 seam，从翻卡到检查点没有第二次读档窗口。
    await _sendInjectedAfterGate(
      '选第 ${groupIndex + 1} 组',
      disambigFactText(groupIndex + 1, ids, nonce),
    );
  }

  /// T-B2：设备探针注入——直接经既有 LoopDisambiguation 臂构造卡片，
  /// 零 streamChat、零 send、零用户气泡。
  /// 设备 debug 通道专用（kDebugMode 门在 main.dart 侧）。
  void injectDisambiguationForProbe(List<List<String>> groups) {
    for (final g in groups) {
      if (g.isEmpty) return;
    }
    _patch(entries: [
      ..._dropTrailingPill(state.entries),
      DisambigCard(groups, CardPhase.pending),
    ]);
  }

  /// A2-1 最近一次编辑/重试的锚点（@visibleForTesting）：widget 测试据此
  /// 断言 UI 传的是当前气泡 index，而不是靠文本倒查。
  @visibleForTesting
  int? lastEditUserIndex;
  @visibleForTesting
  int? lastRetryAssistantIndex;

  /// B2-2：nonce → 参照照片 id（只在内存，重启即失效→编辑/重试如实披露）。
  final Map<String, String> _refIdByNonce = {};

  /// B2-2：从原轮 UserBubble 的 nonce 找回参照 id；命中则生成新 nonce 事实
  /// 注入（只走 wire，不落 entries/blob），并把新 nonce 写到新气泡供下次编辑。
  /// 查不到（重启/旧 blob）=显式无参照，附失效披露，不回退到 ImagesRow 兜底。
  ({String? facts, String? nonce, bool stale}) _resolveEditReference(int idx) {
    final nonce = (state.entries[idx] as UserBubble).refNonce;
    final id = nonce == null ? null : _refIdByNonce[nonce];
    // 没有 nonce 的普通气泡 = 本就没有参照，不算失效，不追加披露。
    if (nonce == null) return (facts: null, nonce: null, stale: false);
    if (id == null) return (facts: null, nonce: null, stale: true);
    final newNonce = newDisambigFactNonce();
    _refIdByNonce[newNonce] = id;
    return (
      facts: referenceFactText(id, newNonce),
      nonce: newNonce,
      stale: false
    );
  }

  /// 编辑重发：先过模式门，再以 [userIndex] 锚定目标 UserBubble，
  /// 删除该轮之后所有条目并重跑。无索引时兼容旧调用（文本倒查最近一条）。
  Future<void> editAndResend(String originalText, String newText,
      {int? userIndex}) async {
    if (state.busy || _modeCheckInFlight || newText.trim().isEmpty) return;
    if (!await _gateBeforeMutation()) return;
    if (!mounted) return;
    final trimmed = newText.trim();

    int? idx;
    if (userIndex != null) {
      if (userIndex >= 0 &&
          userIndex < state.entries.length &&
          state.entries[userIndex] is UserBubble) {
        idx = userIndex;
      }
    } else {
      for (var i = state.entries.length - 1; i >= 0; i--) {
        final e = state.entries[i];
        if (e is UserBubble && e.text == originalText) {
          idx = i;
          break;
        }
      }
    }
    if (idx == null) return; // 未找到
    lastEditUserIndex = idx;

    _cancelRequested = false;
    // preCount = 被编辑的 UserBubble 位置（用于 _dropTurnPills）——M7 后由
    // _beginTurn 返回平移值 turnPre。
    final newHistory = _truncateHistoryAfterEntryIndex(idx);
    final ref = _resolveEditReference(idx);

    final turnPre = _beginTurn(
      text: trimmed,
      entries: [
        ...state.entries.sublist(0, idx),
        UserBubble(trimmed, refNonce: ref.nonce),
        StatusPill('正在思考…'),
        if (ref.stale)
          SystemNoteEntry('本轮原始参照已失效，请从照片详情重新发起'),
      ],
      history: newHistory,
      preCount: idx,
      factSummary: ref.facts,
    );
    await _runLoop(trimmed, turnPre,
        extraUserFacts: ref.facts, suppressImplicitReference: ref.stale);
  }

  /// 重试：先过模式门，再以 [assistantIndex] 锚定目标助手气泡（无索引时
  /// 取最近一条），从对应 user 之后截断、按同文本重跑（最小语义：不保留
  /// 后续轮次）。本地档拒绝发生在任何截断/写库之前。
  Future<void> retryFrom(String userTextParam, {int? assistantIndex}) async {
    if (state.busy || _modeCheckInFlight) return;
    if (!await _gateBeforeMutation()) return;
    if (!mounted) return;

    int? targetIdx;
    if (assistantIndex != null) {
      if (assistantIndex >= 0 &&
          assistantIndex < state.entries.length &&
          state.entries[assistantIndex] is AssistantBubble) {
        targetIdx = assistantIndex;
      }
    } else {
      for (var i = state.entries.length - 1; i >= 0; i--) {
        if (state.entries[i] is AssistantBubble) {
          targetIdx = i;
          break;
        }
      }
    }
    if (targetIdx == null) return;
    lastRetryAssistantIndex = targetIdx;

    // 从目标 user 之后截断：与 editAndResend 同型，删掉目标之后全部
    // entries/history（助手、pill、note、卡片及后续轮次），末尾重跑。
    int? userIdx;
    for (var i = targetIdx - 1; i >= 0; i--) {
      final e = state.entries[i];
      if (e is UserBubble &&
          (assistantIndex != null || e.text == userTextParam)) {
        userIdx = i;
        break;
      }
    }
    if (userIdx == null) return;

    _cancelRequested = false;
    final newHistory = _truncateHistoryAfterEntryIndex(userIdx);
    final preCount = userIdx;
    final bubble = state.entries[userIdx] as UserBubble;
    final targetText = bubble.text;
    final ref = _resolveEditReference(userIdx);
    final turnPre = _beginTurn(
      text: targetText,
      entries: [
        ...state.entries.sublist(0, userIdx),
        UserBubble(targetText, refNonce: ref.nonce),
        StatusPill('正在思考…'),
        if (ref.stale)
          SystemNoteEntry('本轮原始参照已失效，请从照片详情重新发起'),
      ],
      history: newHistory,
      preCount: preCount,
      factSummary: ref.facts,
    );
    await _runLoop(targetText, turnPre,
        extraUserFacts: ref.facts, suppressImplicitReference: ref.stale);
  }

  /// 截断 history：保留目标 entry 对应 UserBubble 之前的内容。
  /// 同文本多轮时按目标 entry 之前的同文 UserBubble 计数做第几次匹配，
  /// 窗口内匹配数不足则清空——绝不截到第二条同文 user 之后。
  List<WireMessage> _truncateHistoryAfterEntryIndex(int idx) {
    final entries = state.entries;
    final e = entries[idx];
    if (e is! UserBubble) return const [];
    final text = e.text;
    var occurrence = 1;
    for (var i = 0; i < idx; i++) {
      if (entries[i] is UserBubble && (entries[i] as UserBubble).text == text) {
        occurrence++;
      }
    }
    var seen = 0;
    for (var i = 0; i < state.history.length; i++) {
      final m = state.history[i];
      if (m['role'] == 'user' && m['content'] == text) {
        seen++;
        if (seen == occurrence) return state.history.sublist(0, i);
      }
    }
    return const [];
  }

  Future<void> _runLoop(String text, int preCount,
      {String? extraUserFacts, bool suppressImplicitReference = false}) async {
    // A3：send/选组入口已先行过期；编辑重发/重试直调本函数，统一在此
    // 兜底——任何新一轮开始都没有残留可点的旧消歧卡。
    _patch(entries: _expirePendingDisambig(state.entries));
    // 所有聊天入口共用的最后一道模式门：send/编辑重发/重试与轮中切档
    // 都不得把历史、工具结果或缩略图发给云端 LLM。
    if (!await cloudChatAllowed()) {
      if (!mounted) return;
      await _rejectLocalChat();
      return;
    }
    if (!mounted) return;
    if (_checkpointWriteFailed) _noteCheckpointFailure();
    // B2-3：按本轮 LoopViewed 到达顺序记图行，建议引用固定到首个命中行，
    // 后续新图行到达不重算（折叠豁免也以固定下标为准）。
    final turnImageRows = <List<String>>[];
    try {
      // #129：memory 行与 loop/deps 构造原先在 try 外——DB 读或 ToolDeps
      // 构造抛出会带着 busy=true 逃出 send（无错误气泡、无终态，控制器
      // 永久卡死）。一并收进 try 走统一错误臂。
      final memoryLine = _buildIgnoredMemoryLine();
      // 隐式参照逐轮派生（不跨轮泄漏）：详情页注入的 id 优先；否则
      // 用户说「这张」且最近 ImagesRow 存在时取该行首图。tool 层只在
      // find_similar/find_duplicates 缺 photo_id 时兜底，无参照零行为变化。
      final injectedRef = extraUserFacts == null
          ? null
          : _extractRefFromFact(extraUserFacts);
      final refId = injectedRef ??
          (suppressImplicitReference
              ? null
              : implicitReferenceId(state.entries, text));
      // A3-2：所有聊天入口都经 _runLoop，此处一处作废旧轮 deps。
      _activeDeps?.isRoundActive = false;
      final baseDeps = _makeDeps();
      _activeDeps = baseDeps;
      baseDeps.implicitPhotoId = refId;
      final events = debugLoopEvents ??
          AgentLoop(
            client: _channel,
            tools: baseDeps,
            thumbDataUri: thumb ?? (_) async => null,
            cancelRequested: () => _cancelRequested,
            cancelNetwork: _cancelCurrentRequest,
          ).run(text, [
            ...state.history,
            if (extraUserFacts != null) userText(extraUserFacts),
          ], memoryPrefix: memoryLine, stripHistoryFact: extraUserFacts);
      await for (final ev in events) {
        if (!mounted) return;
        switch (ev) {
          case LoopStatus(:final label, :final step, :final elapsedSec):
            _patch(entries: [
              ..._dropTrailingPill(state.entries),
              StatusPill(label, step: step, elapsedSec: elapsedSec),
            ]);
            _restartElapsedTicker();
          case LoopSystemNote(:final text):
            // K5：截断披露每会话只落一条——历史一直超窗时每轮顶部都会发同一句
            // （loop 行为不动），本会话已有同文条目就不再落盘；其余系统披露
            // （中断/零证据）每轮各一条，不去重。
            if (text == kHistoryTruncationNote &&
                state.entries
                    .whereType<SystemNoteEntry>()
                    .any((e) => e.text == text)) {
              break;
            }
            // RF-P：首条 delta 之前的 note 立即落独立条目；答案已开始后
            // 到达的 note（零证据披露）仍走答案后落点。不进状态 history。
            final entries = _dropTrailingPill(state.entries);
            _patch(entries: entries.lastOrNull is AssistantBubble
                ? _placeSystemNoteAfterAnswer(state.entries, text)
                : [...entries, SystemNoteEntry(text)]);
          case LoopTextDelta(:final text):
            // 全部 delta 并入同一条 AssistantBubble：首条开气泡，后续原地扩展。
            final entries = _dropTrailingPill(state.entries);
            final last = entries.lastOrNull;
            if (last is AssistantBubble) {
              _patch(entries: [
                ...entries.sublist(0, entries.length - 1),
                AssistantBubble('${last.text}$text'),
              ]);
            } else {
              _patch(entries: [...entries, AssistantBubble(text)]);
            }
          case LoopViewed(:final photoIds):
            // 找最后一个非 StatusPill 条目（跳过中间的状态 pill）
            final entries = _dropTrailingPill(state.entries);
            final last = entries.lastOrNull;
            final dup = last is ImagesRow && listEquals(last.photoIds, photoIds);
            if (!dup) {
              // #174：接在 _dropTrailingPill 结果之后——旧代码接回
              // state.entries 会把尾部 pill 顶进中部滞留（ticker 停跳、双 pill）。
              turnImageRows.add(List<String>.from(photoIds));
              _patch(entries: [...entries, ImagesRow(photoIds)]);
            }
          case LoopProposal(:final proposal, :final viewedCount):
            // #174：同上，卡前先剥尾部过程 pill。
            // T6：若 proposal 有 keepIds，则 selIds 初始化为待删集（全量 - keepIds）
            // 保证卡面显示与执行子集同源；keepIds 为空则 selIds 保持 null（全量现状）。
            _patch(entries: [
              ..._dropTrailingPill(state.entries),
              ConfirmCard(
                proposal,
                CardPhase.pending,
                viewedCount: viewedCount,
                selIds: proposal.keepIds.isNotEmpty
                    ? proposal.photoIds
                        .where((id) => !proposal.keepIds.contains(id))
                        .toList()
                    : null,
              ),
            ]);
          case LoopOrganizeProposal(:final proposal):
            // #174：同上。
            _patch(entries: [
              ..._dropTrailingPill(state.entries),
              OrganizeCard(proposal, CardPhase.pending),
            ]);
          case LoopShareProposal(:final proposal):
            // #174：同上。
            _patch(entries: [
              ..._dropTrailingPill(state.entries),
              ShareCard(proposal, CardPhase.pending),
            ]);
          case LoopSuggest(:final suggestion):
            await _appendSuggestion(suggestion, preCount, turnImageRows);
          case LoopDisambiguation(:final groups):
            _patch(entries: [
              ..._dropTrailingPill(state.entries),
              DisambigCard(groups, CardPhase.pending),
            ]);
          case LoopDone(
              :final newHistory,
              :final interrupted,
              :final stopReason
              ):
            _stopElapsedTicker();
            var doneEntries =
                _suggestsToTurnEnd(_dropTurnPills(preCount), preCount);
            // B3-10：终答是唯一真源——跨 delta 切开的 nonce 碎片在流式放过，
            // 完成那一刻按落库终答原位纠正气泡（正常轮两者相等，零变化）。
            final finalText = () {
              for (final m in newHistory.reversed) {
                if (m['role'] == 'assistant' && m['content'] is String) {
                  final v = m['content'] as String;
                  if (v.isNotEmpty) return v;
                }
              }
              return null;
            }();
            if (finalText != null) {
              final tail = doneEntries.length - 1;
              if (tail >= preCount && doneEntries[tail] is AssistantBubble &&
                  (doneEntries[tail] as AssistantBubble).text != finalText) {
                doneEntries = [
                  ...doneEntries.sublist(0, tail),
                  AssistantBubble(finalText),
                ];
              }
            }
            _patch(
              entries: [
                ...(interrupted
                    ? _markTurnCardsFailedAfter(doneEntries, preCount)
                    : doneEntries),
                if (interrupted) SystemNoteEntry(kInterruptedFinalNote),
                if (!interrupted && _turnMutateOk > 0)
                  SystemNoteEntry(kTurnWritesNote(_turnMutateOk)),
                StatusPill(interrupted
                    ? (stopReason == 'cancelled' ? '已停止' : '中断')
                    : '完成'),
              ],
              busy: false,
              history: stripDisambigFact(newHistory, extraUserFacts),
            );
            final saved = _persist();
            if (saved && _checkpointWriteFailed) {
              // m15：轮末保存成功——轮内的「存储异常」小字撤掉。
              _checkpointWriteFailed = false;
              _checkpointNoteShown = false;
              _patch(entries: [
                for (final e in state.entries)
                  if (e is! SystemNoteEntry || e.text != kCheckpointFailedNote) e,
              ]);
              _persist();
            }
            final firstUser = state.entries
                .whereType<UserBubble>()
                .firstOrNull
                ?.text;
            if (firstUser != null) {
              unawaited(_nameSession(firstUser));
            }
        }
      }
    } catch (e) {
      // A2-3：用户停止/网络取消走与 LoopDone(cancelled) 同一终态——
      // 不冒「出了点问题」，卡片按 A2-2 标未完成，pill「已停止」。
      final stopped = _cancelRequested ||
          (e is AgentApiException && e.errorCode == 'CANCELLED');
      if (stopped) {
        _stopElapsedTicker();
        _patch(
          entries: [
            ..._markTurnCardsFailedAfter(_dropTurnPills(preCount), preCount),
            SystemNoteEntry(kInterruptedFinalNote),
            StatusPill('已停止'),
          ],
          busy: false,
          history: state.history,
        );
        _persist();
        return;
      }
      // 网络守卫超时单列日志（原 on AgentNetworkTimeout 臂）；
      // 两臂的 _patch 落账块逐字节同，仅气泡文案按异常类型分流。
      if (e is AgentNetworkTimeout) {
        _dlog('[agent] 网络守卫超时（connectGuard）');
      } else {
        _dlog('[agent] 请求失败: $e');
      }
      _stopElapsedTicker();
      final msg = switch (e) {
        AgentNetworkTimeout _ => '网络不太通：请检查网络后稍后再试，或换个说法。',
        AgentApiException(:final statusCode, :final errorCode) =>
          errorCode == 'CONTENT_FILTER'
              ? '内容未通过安全校验，请换更中性的描述或缩小问题范围'
              : errorCode == '1113'
                  ? '余额不足或资源包已用完，请充值后再试'
                  : statusCode == 429
                      ? '当前用量已达上限，请稍后再试'
                      : statusCode == 401 || statusCode == 403
                          ? '服务暂时不可用，请稍后再试（不是你的设置问题）'
                          : statusCode == 400
                              ? '模型没有接受这次请求，换个说法再试一次'
                              : '模型暂时繁忙，稍后再试',
        DioException _ || SocketException _ => '网络异常，请检查网络后重试',
        _ => '出了点问题，稍后再试',
      };
      _patch(
        entries: [
          ..._markTurnCardsFailedAfter(
              _dropTurnPills(preCount), preCount),
          AssistantBubble(msg),
          StatusPill('出错'),
        ],
        busy: false,
        history: [
          ...state.history,
          userText(text),
          assistantMsg(msg, const []),
        ],
      );
      _persist();
    }
  }

  /// 死轮把 entries 中下标 ≥ preCount 的 pending 卡标 failed——四类卡统一
  /// （executed/undone/ignored/其他条目不动；历史卡不动——preCount 是回合
  /// 开始时快照）。failed=系统故障，非用户主动忽略：不写忽略指纹/agent_memory，
  /// 卡面只显示「本轮未完成」且无可点项（A2-2）。
  List<ChatEntry> _markTurnCardsFailedAfter(
      List<ChatEntry> entries, int preCount) {
    var changed = false;
    final out = <ChatEntry>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (i < preCount) {
        out.add(e);
        continue;
      }
      if (e is ConfirmCard && e.phase == CardPhase.pending) {
        out.add(ConfirmCard(e.proposal, CardPhase.failed,
            selIds: e.selIds,
            executedIds: e.executedIds,
            viewedCount: e.viewedCount));
        changed = true;
      } else if (e is OrganizeCard && e.phase == CardPhase.pending) {
        out.add(OrganizeCard(e.proposal, CardPhase.failed));
        changed = true;
      } else if (e is ShareCard && e.phase == CardPhase.pending) {
        out.add(ShareCard(e.proposal, CardPhase.failed,
            thumbFallback: e.thumbFallback, skipped: e.skipped));
        changed = true;
      } else if (e is DisambigCard && e.phase == CardPhase.pending) {
        out.add(DisambigCard(e.groups, CardPhase.failed));
        changed = true;
      } else {
        out.add(e);
      }
    }
    return changed ? out : entries;
  }

  void executeProposal(CleanupProposal p) =>
      executeProposalIds(p, _cardOf(p)?.selIds ?? p.photoIds);

  /// T20：复核页按勾选子集执行（写路/守卫与全量一致——
  /// 卡面与撤销共用本次真实软删集合；旧 blob 无 ex 时撤销回退整卡）。
  void executeProposalIds(CleanupProposal p, List<String> ids) {
    // #176：相位门——仅 pending 卡可执行。executed 卡的 selIds 已被
    // 丢弃，二次执行会经 `?? p.photoIds` 回退全量、把用户刻意排除的
    // 照片也软删；重复点击/过期回调在此直接 no-op。
    final card = _cardOf(p);
    if (card == null || card.phase != CardPhase.pending) return;
    // #175：执行面只认提案内 id——恢复 blob 的 sel 字段或越界调用携带
    // 提案外 id 时按提案子集收窄，绝不软删确认卡范围之外的任何照片。
    final scoped = [for (final id in ids) if (p.photoIds.contains(id)) id];
    if (scoped.isEmpty) {
      // B3-6：空勾选不静默、不谎称「已清理」——卡保持 pending，只追加一行披露。
      _patch(entries: [
        ...state.entries,
        SystemNoteEntry('没有勾选照片，未执行清理'),
      ]);
      _persist();
      return;
    }
    // A3-1：本次能删的只有执行前仍在库里的活行；先复核，避免拿请求集冒充执行集。
    int n;
    final liveScoped = <String>[];
    final actuallyDeleted = <String>[];
    try {
      for (final id in scoped) {
        if (_db.photoMeta.findLiveById(id) != null) liveScoped.add(id);
      }
      n = _db.photoMeta.markDeleted(liveScoped);
      // 执行后逐 id 回查得到真实集合；n 只用于 no-op 分支，不用 take(n) 猜集合。
      for (final id in liveScoped) {
        if (_db.photoMeta.findLiveById(id) == null) actuallyDeleted.add(id);
      }
    } catch (e) {
      _dlog('[agent] 清理执行失败: $e');
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('清理没成功，请稍后再试'),
        StatusPill('出错'),
      ]);
      return; // 卡停留 pending，可重试
    }
    if (n == 0 || actuallyDeleted.isEmpty) {
      // A6：no-op 不显「已执行」——这批照片已不在库（可能清理过）
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('这批照片已经清理过了，不用再执行。'),
        StatusPill('完成'),
      ]);
      return;
    }
    final disclosed = actuallyDeleted.length < scoped.length;
    final entries = <ChatEntry>[];
    for (final e in state.entries) {
      if (e is ConfirmCard && _matches(e.proposal, p)) {
        entries.add(
            ConfirmCard(p, CardPhase.executed, executedIds: actuallyDeleted));
        if (disclosed) {
          entries.add(SystemNoteEntry(
              '其中 ${scoped.length - actuallyDeleted.length} 张已不在相册或未被本次删除，未执行'));
        }
      } else {
        entries.add(e);
      }
    }
    _patch(entries: entries);
    _writeCardActionCheckpoint(entries); // busy 中即时落盘卡相位
    _persist();
    onLibraryWrite?.call(); // R2-6：软删生效即时刷新网格
  }

  ConfirmCard? _cardOf(CleanupProposal p) {
    for (final e in state.entries.reversed) {
      if (e is ConfirmCard && _matches(e.proposal, p)) return e;
    }
    return null;
  }

  /// 复核网格勾选实时同步（仅 pending 期；网格 onSelectionChanged 调用）。
  void setCardSelection(CleanupProposal p, List<String> ids) {
    final card = _cardOf(p);
    if (card == null || card.phase != CardPhase.pending) return;
    _patch(entries: [
      for (final e in state.entries)
        if (identical(e, card))
          ConfirmCard(card.proposal, CardPhase.pending, selIds: ids)
        else
          e,
    ]);
    _persist();
  }

  void undoProposal(CleanupProposal p) {
    // #176：撤销门——仅 executed 卡可撤销。pending/ignored 卡没有已删
    // 集合，相位翻 undone 会谎报状态。
    final card = _cardOf(p);
    if (card == null || card.phase != CardPhase.executed) return;
    // 撤销只恢复 executedIds；旧 blob 无 ex 或空列表时回退整卡。
    final restoreIds = (card.executedIds == null || card.executedIds!.isEmpty)
        ? p.photoIds
        : card.executedIds!;
    final expected = card.executedIds?.length ?? p.photoIds.length;
    int n;
    try {
      n = _db.photoMeta.restore(restoreIds);
      if (n > 0) onLibraryWrite?.call(); // R2-6：撤销回显即时刷新网格
    } catch (e) {
      _dlog('[agent] 撤销失败: $e');
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('撤销没成功，请稍后再试'),
        StatusPill('出错'),
      ]);
      return; // 卡停留 executed，可再撤销
    }
    if (n == 0) {
      // B3-6：墓碑零恢复——卡保持 executed，不谎报已撤销。
      _patch(entries: [
        ...state.entries,
        SystemNoteEntry('已过回收站保留期，照片无法撤销恢复'),
      ]);
      _persist();
      return;
    }
    final entries = [
      for (final e in state.entries)
        if (e is ConfirmCard && _matches(e.proposal, p))
          ConfirmCard(p, CardPhase.undone, executedIds: card.executedIds)
        else
          e,
    ];
    if (n > 0 && n < expected) {
      entries.add(SystemNoteEntry('只恢复了 $n 张，其余已过回收站保留期'));
    }
    _patch(entries: entries);
    _writeCardActionCheckpoint(entries);
    _persist();
  }

  /// T21/A22：忽略提案——不动照片，卡收「已忽略」灰字；
  /// hasUndoableCards 只认 executed，忽略卡不触发清空二次确认。
  void ignoreProposal(CleanupProposal p) {
    _persistIgnoredFingerprint(p); // 新增：写 memory
    final entries = [
      for (final e in state.entries)
        if (e is ConfirmCard && _matches(e.proposal, p))
          ConfirmCard(p, CardPhase.ignored,
              selIds: e.selIds)
        else
          e,
    ];
    _patch(entries: entries);
    _writeCardActionCheckpoint(entries);
    _persist();
  }

  void _persistIgnoredFingerprint(CleanupProposal p) {
    if (p.photoIds.isEmpty) return; // guard: empty photoIds = no memory entry
    _deleteIgnoredKeysFor(p); // 迁移期：清旧键后再写新理由键
    _db.agentMemory.upsert(ignoredFingerprintKey(p), _fingerprintValue(p.reason));
  }

  /// B3-8：删本组的所有忽略记录——新理由键 + 纯 photoIds 旧键。
  void _deleteIgnoredKeysFor(CleanupProposal p) {
    if (p.photoIds.isEmpty) return;
    _db.agentMemory.delete(ignoredFingerprintKey(p));
    _db.agentMemory.delete(_legacyIgnoredFingerprintKey(p));
  }

  /// injection-4（安全批次 2 S4）：理由是模型写的、含库文本——写入前先净化
  /// （指令前缀/[系统]/换行/竖线），再按 sanitizeName 默认 60 字截断。
  String _fingerprintValue(String reason) =>
      sanitizeName(neutralizeAuthorityMarkers(reason));

  /// T4：撤销忽略——删除 memory 行，卡相位不变（仅清未来抑制）。
  void undoIgnore(CleanupProposal p) {
    if (p.photoIds.isEmpty) return;
    _deleteIgnoredKeysFor(p);
    // 不改卡相位（ignored 仍是 ignored，只清未来抑制）
  }

  /// 一步重开（2026-10-12 用户拍板）：已忽略提案在用户显式再要求时，
  /// 删指纹 + 卡回 pending——不重新生成提案（用户要的就是这批）。
  void reopenIgnoredProposal(CleanupProposal p) {
    _deleteIgnoredKeysFor(p);
    final entries = [
      for (final e in state.entries)
        if (e is ConfirmCard && _matches(e.proposal, p))
          ConfirmCard(e.proposal, CardPhase.pending, selIds: e.selIds)
        else
          e,
    ];
    _patch(entries: entries);
    _writeCardActionCheckpoint(entries);
    _persist();
  }

  /// B3 U1：分享卡执行——逐张解析原图（失败兜底缩略图，再失败跳过），
  /// 调起系统分享面板。成功=「已调起」（发送由用户在面板完成，卡不谎称
  /// 已发送，M2/receipt-honesty #184）；失败=卡停留 pending 可重试。
  Future<void> executeShareProposal(ShareProposal p) async {
    // #176/#177 同款相位门：仅 pending 卡可执行。
    final card = _shareCardOf(p);
    if (card == null || card.phase != CardPhase.pending) return;
    var fallback = 0;
    var skipped = 0;
    final paths = <String>[];
    for (final id in p.photoIds) {
      // m23（安全批次 2 S5）：已清理的照片不进分享（旧代码会把它们的
      // 缩略图路径也交给系统面板）。
      if (_db.photoMeta.findLiveById(id) == null) {
        skipped++;
        continue;
      }
      // 原图解析 idiom 同 photo_detail_page：photo_meta.path 存
      // relativePath 非文件路径，须经 photo_manager 反查。
      String? path;
      try {
        final asset = await AssetEntity.fromId(id);
        path = (await asset?.file)?.path;
      } catch (_) {/* 测试环境/媒体已删 → 缩略图兜底 */}
      if (path == null) {
        path = _db.photoMeta.findLiveById(id)?.thumbPath;
        if (path != null) fallback++;
      }
      if (path == null) {
        skipped++; // m5：缩略图也没有→跳过该张，回执披露
        continue;
      }
      paths.add(path);
    }
    if (paths.isEmpty) {
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('没有可分享的照片，请稍后再试'),
        StatusPill('出错'),
      ]);
      return; // 卡停留 pending
    }
    bool ok;
    try {
      ok = await shareImages(paths);
    } catch (e) {
      _dlog('[agent] 分享执行失败: $e');
      ok = false;
    }
    if (!ok) {
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('分享没成功，请稍后再试'),
        StatusPill('出错'),
      ]);
      return; // 卡停留 pending，可重试
    }
    _patch(entries: [
      for (final e in state.entries)
        if (e is ShareCard && e.proposal.id == p.id)
          ShareCard(p, CardPhase.executed,
              thumbFallback: fallback, skipped: skipped)
        else
          e,
    ]);
    _persist();
  }

  /// #177：分享卡定位（与 _replaceOrganizeCard 同一 id 匹配口径）。
  ShareCard? _shareCardOf(ShareProposal p) {
    for (final e in state.entries.reversed) {
      if (e is ShareCard && e.proposal.id == p.id) return e;
    }
    return null;
  }

  /// B3 U1/A4：忽略分享卡——无 memory fingerprint（分享无「重复问」痛点）。
  void ignoreShareProposal(ShareProposal p) {
    _patch(entries: [
      for (final e in state.entries)
        if (e is ShareCard && e.proposal.id == p.id)
          ShareCard(e.proposal, CardPhase.ignored)
        else
          e,
    ]);
    _persist();
  }

  /// T3：构建 ignored-memory 注入行。
  /// 返回 null 表示无有效记忆。
  String? _buildIgnoredMemoryLine() {
    final ttlMs = 7 * 24 * 3600 * 1000; // 7 天
    final since = DateTime.now().millisecondsSinceEpoch - ttlMs;
    final entries = _db.agentMemory.listSince(since);
    if (entries.isEmpty) return null;
    final capped = entries.take(5).toList();
    // S4：旧库里的原值读出时同样净化（写入侧净化只管新行）。
    final reasons = capped
        .map((e) => sanitizeName(neutralizeAuthorityMarkers(e.$2)))
        .join('；');
    return '以下清理方向用户已明确忽略过，不要主动换理由重提：$reasons'
        '（用户主动要求清理时不受此限制，忽略卡会提供一键重开）';
  }

  /// Top4：organize 提案确认执行。merge/rename/merge_persons/split_person 落库 + 卡转 executed。
  Future<void> executeOrganizeProposal(OrganizeProposal p) async {
    // #177：相位门——仅 pending 卡可执行。重复点击/已执行卡不得再次
    // 落库（rename 幂等但 merge_persons/split_person 重放有真实副作用）。
    final card = _organizeCardOf(p);
    if (card == null || card.phase != CardPhase.pending) return;
    // M9（安全批次 2 S5）：旧版本相册卡没有钉相册 id——按名重查会落到同名
    // 新建的相册上；转 ignored 并提示重新生成，库零改动。
    if ((p.action == 'remove_from_album' || p.action == 'delete_album') &&
        p.albumId == null) {
      _replaceOrganizeCard(p, CardPhase.ignored);
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        SystemNoteEntry('这张卡来自旧版本，缺少相册标识，请让助手重新生成'),
      ]);
      _persist();
      return;
    }
    try {
      // 执行前存在性复查：同轮先执行的提案可能已删掉本卡目标（如先执行
      // 「c2 并入 c3」再点「c1 并入 c2」）——盲目落库会把成员指到已删除
      // 的簇/人物，留下分类页不可见的孤儿行。缺失则走统一失败路径，
      // 卡保持 pending。
      if (p.action == 'rename' || p.action == 'merge') {
        final hit =
            _db.clusterDao.listAll().any((c) => c.clusterId == p.targetCid);
        if (!hit) throw StateError('目标簇 ${p.targetCid} 已不存在');
        // 合并的 **源簇** 同样要复查：mergeClusters 对已删除的源簇
        // UPDATE 0 行、DELETE 空操作、不抛错，卡会翻 executed 而实际没合并。
        if (p.action == 'merge') {
          final ids = _db.clusterDao.listAll().map((c) => c.clusterId).toSet();
          final gone = [
            for (final s in p.sources)
              if (!ids.contains(s.$1)) s.$1
          ];
          if (gone.isNotEmpty) throw StateError('源簇 ${gone.join(', ')} 已不存在');
        }
      } else if (p.action == 'merge_persons' || p.action == 'split_person') {
        final ids = _db.faceDao.listPersons().map((pr) => pr.id).toSet();
        final hit = ids.contains(p.targetPersonId);
        if (!hit) throw StateError('目标人物 ${p.targetPersonId} 已不存在');
        // 对抗复审 F4（2026-11-10）：merge 的 dropId 漏查——同轮先执行
        // 「p2 并入 p1」再点旧卡「p2 并入 p3」时，face UPDATE 0 行、
        // deletePerson 空操作、不抛错，卡照翻 executed 而什么都没合并。
        if (p.action == 'merge_persons' && p.sources.isNotEmpty) {
          final drop = p.sources.first.$1;
          if (!ids.contains(drop)) throw StateError('人物 $drop 已不存在');
        }
      } else if (p.action == 'remove_from_album' ||
          p.action == 'delete_album') {
        // B3 U2：相册执行前存在性复查（同轮先执行的 delete_album 可能
        // 已删掉本卡目标；deleteAlbum 对已删 id 空操作不抛错，会谎报已执行）。
        // M9：只认出卡时钉住的相册 id——同名重建的新相册不是用户确认过的那张。
        if (_db.userAlbum.albumNameById(p.albumId!) == null) {
          throw StateError('相册已不存在');
        }
      }
      // B1-8：成员锚点复查——重聚后旧卡的目标可能仍在，但成员已换一批；
      // 照执行会把整理动作落到用户没有确认过的照片上。旧 blob 无锚点
      // (null) 走原有存在性检查路径，保持向后兼容。
      final anchor = p.anchorMemberIds;
      if (anchor != null) {
        final Set<String> live;
        if (p.action == 'rename' || p.action == 'merge') {
          live = _db.clusterDao
              .liveClusterMembers()
              .where((m) => m.clusterId == p.targetCid)
              .map((m) => m.photoId)
              .toSet();
          if (p.action == 'merge') {
            for (final s in p.sources) {
              live.addAll(_db.clusterDao
                  .liveClusterMembers()
                  .where((m) => m.clusterId == s.$1)
                  .map((m) => m.photoId));
            }
          }
        } else if (p.action == 'merge_persons' ||
            p.action == 'split_person') {
          live = {
            ..._db.faceDao.photoIdsOfPerson(p.targetPersonId ?? ''),
            for (final s in p.sources)
              ..._db.faceDao.photoIdsOfPerson(s.$1),
          };
        } else if (p.action == 'remove_from_album') {
          // M9：要移出的 id 仍全是成员才算未变（出卡时 anchor=移出集）。
          final rm = (p.splitPhotoIds ?? const <String>[]).toSet();
          live = {
            for (final id in _db.userAlbum.albumPhotoIds(p.albumId!))
              if (rm.contains(id)) id,
          };
        } else if (p.action == 'delete_album') {
          live = _db.userAlbum.albumPhotoIds(p.albumId!).toSet();
        } else {
          live = const <String>{};
        }
        if (live.length != anchor.length ||
            !anchor.every((id) => live.contains(id))) {
          _replaceOrganizeCard(p, CardPhase.ignored);
          _patch(entries: [
            ..._dropTrailingPill(state.entries),
            SystemNoteEntry(p.albumId != null
                ? '相册成员已变化，这张提案不再适用，请重新确认'
                : '分类已更新，这张提案不再适用，请重新确认'),
          ]);
          _persist();
          return;
        }
      }
      if (p.action == 'rename') {
        _db.clusterDao.setName(p.targetCid!, p.newName!, nameSrc: 'user');
      } else if (p.action == 'merge') {
        _db.clusterDao.mergeClusters(
            p.targetCid!, [for (final s in p.sources) s.$1]);
      } else if (p.action == 'merge_persons') {
        _db.faceDao.mergePersons(
            keepId: p.targetPersonId!,
            dropId: p.sources.first.$1,
            markUserTouched: true);
      } else if (p.action == 'split_person') {
        _db.db.execute('BEGIN');
        try {
          // 新建一个未命名人物
          final newPersonId = 'p${_db.faceDao.nextPersonNumber().toString().padLeft(4, '0')}';
          _db.faceDao.insertPerson(
            PersonRow(
              id: newPersonId,
              name: null,
              centroid: Float32List(512),
              size: 0,
            ),
            userTouched: true,
          );
          // 把指定的照片从原人物移到新人物
          final sourcePersonId = p.targetPersonId!;
          // 与新建同事务置位：任一步失败整批回滚，不留未冻结的新人物。
          _db.faceDao.markPersonUserTouched(sourcePersonId);
          final photoIds = p.splitPhotoIds ?? [];
          final sourceFaces = _db.faceDao.facesOfPerson(sourcePersonId);
          for (final face in sourceFaces) {
            if (photoIds.contains(face.photoId)) {
              _db.faceDao.moveFaceToPerson(face.id, newPersonId);
            }
          }
          // 更新双方 size（R2-8：person.size canonical=活照片上的脸数，
          // facesOfPerson JOIN deleted=0 与 repairPersons 同口径）
          final sourceSize = _db.faceDao.facesOfPerson(sourcePersonId).length;
          _db.faceDao.updatePerson(sourcePersonId, size: sourceSize);
          final newSize = _db.faceDao.facesOfPerson(newPersonId).length;
          _db.faceDao.updatePerson(newPersonId, size: newSize);
          _db.db.execute('COMMIT');
        } catch (e) {
          _db.db.execute('ROLLBACK');
          rethrow;
        }
      } else if (p.action == 'remove_from_album') {
        // B3 U2：移出成员（照片本体不动）；M9：按钉住的相册 id 落库。
        _db.userAlbum.removePhotos(
            p.albumId!, p.splitPhotoIds ?? const <String>[]);
      } else if (p.action == 'delete_album') {
        _db.userAlbum.deleteAlbum(p.albumId!);
      } else {
        // 沿用外层 catch 的中文失败气泡，不把未识别动作冒充已执行。
        throw StateError('未知整理动作：${p.action}');
      }
    } catch (e) {
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('整理提案执行失败'),
        StatusPill('出错'),
      ]);
      return;
    }
    _replaceOrganizeCard(p, CardPhase.executed);
    _persist();
    onLibraryWrite?.call(); // R2-6：rename/merge/split/相册卡动作即时刷新
  }

  void ignoreOrganizeProposal(OrganizeProposal p) {
    _replaceOrganizeCard(p, CardPhase.ignored);
    // #109：忽略决定与 execute/ignore(确认卡) 同检查点落库——缺这句时
    // 进程死亡后卡会从旧 blob 复活成 pending、执行钮重新可用，用户决定
    // 被静默反转。
    _persist();
  }

  /// rename/remove_from_album 提供撤销（merge/delete_album 不可撤——D4）。
  Future<void> undoOrganizeProposal(OrganizeProposal p) async {
    // #177：撤销门——仅 executed 卡可撤销。pending 卡从未执行过反向写库，
    // 放行会把从未发生的状态伪装成「已撤销」。
    final card = _organizeCardOf(p);
    if (card == null || card.phase != CardPhase.executed) return;
    if (p.action == 'rename') {
      if (p.oldName == null) return;
      _db.clusterDao.setName(p.targetCid!, p.oldName!,
          nameSrc: p.oldNameSrc ?? 'auto');
      onLibraryWrite?.call(); // R2-6：改名撤销即时回显
    } else if (p.action == 'remove_from_album') {
      // B3 U2：撤销=原样 re-add 成员行（照片本体从未动过）。
      // M9：只认出卡时钉住的相册 id——同名重建的新相册不得被塞进旧成员；
      // 旧卡无 id 无从定位。
      final albumId = p.albumId;
      if (albumId == null) return;
      if (_db.userAlbum.albumNameById(albumId) == null) return; // 相册已被删：卡保持 executed
      final ids = p.splitPhotoIds;
      if (ids == null || ids.isEmpty) return;
      _db.userAlbum.addToAlbum(albumId, ids);
      onLibraryWrite?.call(); // R2-6：移出撤销 re-add 即时回显
    } else {
      return; // merge/delete_album：不可撤
    }
    _replaceOrganizeCard(p, CardPhase.undone);
    _persist();
  }

  /// #177：organize 卡定位（与 _replaceOrganizeCard 同一 id 匹配口径）。
  OrganizeCard? _organizeCardOf(OrganizeProposal p) {
    for (final e in state.entries.reversed) {
      if (e is OrganizeCard && e.proposal.id == p.id) return e;
    }
    return null;
  }

  void _replaceOrganizeCard(OrganizeProposal p, CardPhase phase) {
    _patch(entries: [
      for (final e in state.entries)
        if (e is OrganizeCard && e.proposal.id == p.id)
          OrganizeCard(e.proposal, phase)
        else
          e,
    ]);
  }

  /// 存在已执行且撤销入口仍在的卡（T5/A13/B2-4：清空/删除会话二次确认门槛）。
  bool get hasUndoableCards => state.entries.any(isExecutedUndoableCard);

  /// B2-4：只读检查任意会话（含非活跃）是否留有可撤卡；活跃会话用内存
  /// state，其余查 blob。坏 blob / 缺行按无卡处理，弹框不因此失败。
  bool hasExecutedUndoableCardsInSession(String id) {
    if (id == state.activeSessionId) return hasUndoableCards;
    final raw = _db.agentSession.findById(id)?.data;
    if (raw == null || raw.isEmpty) return false;
    try {
      final obj = jsonDecode(raw);
      if (obj is! Map) return false;
      final entries = obj['entries'];
      if (entries is! List) return false;
      return entries
          .whereType<Map>()
          .map((m) => chatEntryFromJson(m.cast<String, dynamic>()))
          .whereType<ChatEntry>()
          .any(isExecutedUndoableCard);
    } catch (_) {
      return false;
    }
  }

  void clearChat() {
    // busy 时忽略（与 newSession/switchSession 同一守卫）：回合进行中清空
    // 会撕掉 loop 正在追加的 entries/history，LoopDone 还会把整轮写回落库。
    if (state.busy) return;
    _patch(entries: const [], history: const []);
    _persist(); // 清空也落（空 blob 覆写旧内容）
  }

  /// A2-3：一轮唯一停止出口。非 busy no-op；busy 时置停止位、撤网络请求、
  /// 停查重 isolate；终态由 LoopDone/catch 臂统一落，不直接改 entries/history。
  void cancelRound() {
    if (!state.busy) return;
    _cancelRequested = true;
    debugCancelRoundCalls++;
    _cancelCurrentRequest();
    cancelDedupScan();
  }

  void _cancelCurrentRequest() {
    // 只作用于本轮对话请求；_nameChannel 是独立实例（三问②）。
    final ch = _channel;
    if (ch is AgentClient) ch.cancelCurrentRequest();
  }

  // ---- 多会话（T24/拍板①④）----

  /// 启动恢复（provider 构造后调用一次）：打开 updated_at 最新会话；
  /// 空库则新建空会话。禁用态 controller 不调（_NullDb 会炸）。
  Future<void> bootstrap() async {
    if (state.activeSessionId.isNotEmpty) return;
    final latestRow = _db.agentSession.latest();
    if (latestRow == null) {
      _newSessionInPlace();
      return;
    }
    _activateSession(latestRow);
  }

  /// A11：恢复会话时剥掉尾部连续的「正在思考…」pill——进程在回合中被
  /// 杀掉后 blob 末尾残留思考 pill，恢复后 UI 永久显示「思考中」。
  /// 只剥尾部整段连续 run（中间 pill 是历史轮记录，保留）；不触 history；
  /// 不改库内 blob（仅不在 UI 表面化）。无剥除时返回原列表实例。
  List<ChatEntry> _stripTrailingThinkingPills(List<ChatEntry> entries) {
    var end = entries.length;
    while (end > 0) {
      final e = entries[end - 1];
      if (e is StatusPill && e.label == '正在思考…') {
        end--;
      } else {
        break;
      }
    }
    return end == entries.length ? entries : entries.sublist(0, end);
  }

  /// 三站共享（bootstrap/switchSession/deleteSession）：解码 blob 并
  /// 激活该会话——entries/history/id/title/sessions 一次写齐。
  void _activateSession(AgentSessionRow row) {
    final (decoded, decodedHistory, cp) = _decodeBlob(row.data ?? '');
    // 激活任一会话都取代旧的内存检查点：它属于切换前的会话，不能再留给
    // 新会话下一轮写审计行（A1-2）。库内检查点另从 blob 解码为 cp。
    if (_turnCheckpoint != null) {
      _turnCheckpoint = null;
      _turnAuditLines.clear();
    }
    final expired = _expirePendingDisambig(cp?.entries ?? decoded);
    final stripped = _stripTrailingThinkingPills(expired);
    // A3-4：只在跨会话恢复边界归一旧 executed 清理卡——只留历史、不再提供
    // 本会话撤销；executedIds 原样保留，其他相位与其他三类卡不动。
    final needsClosing = stripped.any(
        (e) => e is ConfirmCard && e.phase == CardPhase.executed);
    final normalized = needsClosing
        ? [
            for (final e in stripped)
              if (e is ConfirmCard && e.phase == CardPhase.executed)
                ConfirmCard(e.proposal, CardPhase.closed,
                    selIds: e.selIds, executedIds: e.executedIds)
              else
                e,
          ]
        : stripped;
    // 中断披露只属于没走完的轮：检查点在/消歧卡过期/尾部思考 pill 被剥。
    // 仅归一旧 executed 卡不算中断——卡面已有「已结束」一句，不必谎报轮次。
    final interrupted = cp != null || !identical(stripped, expired);
    final recovered = interrupted || !identical(normalized, stripped);
    _patch(
      // A1：会话激活/重启属于后续上下文，旧轮的 pending 消歧卡一律降为
      // ignored（plan item 3「不再恢复渲染可点旧卡」）；通用 codec 的
      // roundtrip 契约不变，只在恢复边界归一。
      entries: [
        ...normalized,
        if (interrupted) SystemNoteEntry(kRecoveredInterruptedNote),
        if (cp?.factSummary != null && cp!.factSummary!.isNotEmpty)
          SystemNoteEntry('上一轮操作：${cp.factSummary}（未完成）'),
        for (final line in cp?.auditLines ?? const <String>[])
          SystemNoteEntry(line),
      ],
      history: cp?.history ?? decodedHistory,
      activeSessionId: row.id,
      title: row.title,
      sessions: _db.agentSession.listAll(),
    );
    // 整份覆写：turn 键消失、披露行落库、检查点字段随之清空。
    if (recovered) _persist();
  }

  void _newSessionInPlace() {
    _patch(
      entries: const [],
      history: const [],
      activeSessionId:
          DateTime.now().microsecondsSinceEpoch.toRadixString(36),
      title: '新会话',
      sessions: _db.agentSession.listAll(),
    );
  }

  /// 新建会话（busy 时忽略——send 进行中切换会撕裂 loop 写入）。
  void newSession() {
    if (state.busy || state.activeSessionId.isEmpty) return;
    _persist(); // 旧会话先落库
    _newSessionInPlace();
  }

  /// 切换会话（busy 时忽略）。
  void switchSession(String id) {
    if (state.busy || id == state.activeSessionId) return;
    _persist();
    // findById 载 data（listAll 不载）；row 缺失时保持原语义：
    // 空 blob + '新会话' 兜底照常激活。
    final row = _db.agentSession.findById(id);
    _activateSession(AgentSessionRow(
      id: id,
      title: row?.title ?? '新会话',
      createdAt: 0,
      updatedAt: 0,
      data: row?.data,
    ));
  }

  void renameSession(String id, String title) {
    if (title.trim().isEmpty) return;
    final t = title.trim();
    if (id == state.activeSessionId) {
      _patch(title: t);
      _persist();
    } else {
      final data = _db.agentSession.loadData(id);
      if (data == null) return;
      final row = _db.agentSession.listAll().firstWhere((r) => r.id == id);
      _db.agentSession.save(AgentSessionRow(
          id: id,
          title: t,
          createdAt: row.createdAt,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
          data: data));
      _patch(sessions: _db.agentSession.listAll());
    }
  }

  /// 删除会话；删的是活跃会话 → 切到最新余会话，全空则新建。
  void deleteSession(String id) {
    if (state.busy) return;
    _db.agentSession.delete(id);
    if (id == state.activeSessionId) {
      final next = _db.agentSession.latest();
      if (next == null) {
        _newSessionInPlace();
        return;
      }
      _activateSession(next);
    } else {
      _patch(sessions: _db.agentSession.listAll());
    }
  }

  void clearEvictedFlag() => _patch(evictedSessions: 0);

  /// 落库（spec T23 检查点：LoopDone/clearChat/卡片三动作/切换/删除后；
  /// 同步写 + 异常吞——会话资产非关键数据，不炸主链）。
  bool _persist() {
    if (state.activeSessionId.isEmpty) return false; // 禁用态未 bootstrap
    // #70：回合进行中 state.history 仍是上一轮快照（LoopDone 才换新），
    // busy 中落库会把「新气泡+新卡+旧历史」写成不一致 blob——重启恢复出
    // 有卡无问的会话，模型上下文缺本轮提问。busy 中只改内存，终态
    // （LoopDone/出错后的下一次用户动作）自然补落。
    if (state.busy) return false;
    try {
      // 空会话不物化（2026-10-07 真机反馈：反复「新建会话」→ 空会话
      // 无限堆积）。只跳过「从未落库的空·未命名」会话；已落库的照常
      // 覆写（clearChat 空 blob 覆写语义不变，改名后/有内容的都保留）。
      final existing = _db.agentSession.findById(state.activeSessionId);
      final persisted = existing != null;
      if (!persisted &&
          state.entries.isEmpty &&
          state.history.isEmpty &&
          state.title == '新会话') {
        return true; // 刻意不物化的空会话：无故障
      }
      final data = jsonEncode({
        'v': 1,
        'entries': [for (final e in state.entries) e.toJson()],
        'history': state.history,
      });
      final createdAt = existing?.createdAt ?? DateTime.now().millisecondsSinceEpoch;
      _db.agentSession.save(AgentSessionRow(
          id: state.activeSessionId,
          title: state.title,
          createdAt: createdAt,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
          data: data));
      _turnCheckpoint = null;
      _turnAuditLines.clear();
      final evicted =
          _db.agentSession.evictOverCap(kSessionStoreCap, state.activeSessionId);
      // 列表随每次落库刷新：否则活跃会话自己的保存不出现在会话列表
      // （T25 底部弹层读 state.sessions，切换/新建后才见）。
      _patch(
          evictedSessions: evicted > 0 ? evicted : null,
          sessions: _db.agentSession.listAll());
      return true;
    } catch (e, st) {
      _dlog('[agent] 会话落库失败: $e\n$st');
      _patch(entries: [
        ..._dropTrailingPill(state.entries),
        AssistantBubble('会话保存失败，请检查存储空间'),
        StatusPill('出错'),
      ]);
      return false;
    }
  }

  /// B3-12：按会话 id 记在飞——同一会话只命名一次，不同会话互不阻塞。
  final Set<String> _namingInFlight = <String>{};

  /// B3-12：会话自动命名（T26/拍板②）：首个 LoopDone 后 fire-and-forget；
  /// 首句同步占位，云端名只在标题仍是占位时覆盖；失败留首句并提示一次。
  Future<void> _nameSession(String firstUserText) async {
    final sid = state.activeSessionId;
    if (state.title != '新会话' || !_namingInFlight.add(sid)) return;
    try {
      // 进入 await 前同步落首句占位：第一轮问完标题立即稳定，不会等网络。
      final placeholder = _fallbackName(firstUserText);
      _patch(title: placeholder);
      _persist();
      // 本地档不把首条用户文本发给云端命名器：直接用首句截断作会话名。
      final usedCloud = await cloudChatAllowed();
      if (usedCloud) {
        // F3：轮末刚被限流时把首发让开 2s；占位标题已在屏，用户零可见变化。
        final sleepFuture = namingSleep(const Duration(seconds: 2));
        if (sleepFuture != null) await sleepFuture;
        if (!mounted || state.activeSessionId != sid) return;
      }
      final t = usedCloud
          ? await _cloudSessionName(firstUserText)
          : _fallbackName(firstUserText);
      final capped = t.length > 24 ? t.substring(0, 24) : t;
      if (capped.isEmpty || !mounted || state.activeSessionId != sid) return;
      // 用户手改过标题（含切会话再切回）则不再覆盖。
      if (state.title == placeholder && capped != placeholder) {
        _patch(title: capped);
        _persist();
      }
      // 失败降级首句：只在当前会话追加一条去重披露。
      if (usedCloud &&
          capped == placeholder &&
          mounted &&
          state.activeSessionId == sid &&
          !state.entries
              .whereType<SystemNoteEntry>()
              .any((e) => e.text == kSessionNameFallbackNote)) {
        _patch(entries: [
          ...state.entries,
          SystemNoteEntry(kSessionNameFallbackNote),
        ]);
        _persist();
      }
    } finally {
      // 只摘自己的 sid；旧回调醒来不碰新会话的命名标志。
      _namingInFlight.remove(sid);
    }
  }

  /// 云端命名失败静默降级首条用户消息 12 字；命名通道仅在云端档构造请求。
  Future<String> _cloudSessionName(String firstUserText) async {
    String? named;
    try {
      final buf = StringBuffer();
      await for (final ev in _nameChannel.streamChat(
        messages: [
          sysMsg('你是会话命名器。给下面的对话起一个不超过 12 个字的简短'
              '名字，直接输出名字本身，不要引号不要句号。'),
          userText(firstUserText),
        ],
        tools: const [],
      )) {
        if (ev.contentDelta != null) buf.write(ev.contentDelta);
        if (ev.done != null && ev.done!.content != null) {
          buf.clear();
          buf.write(ev.done!.content);
        }
      }
      named = buf.toString().trim();
    } catch (e) {
      _dlog('[agent] 会话命名失败(降级): $e');
    }
    return (named == null || named.isEmpty)
        ? _fallbackName(firstUserText)
        : named;
  }

  String _fallbackName(String s) {
    final oneLine = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length <= 12 ? oneLine : oneLine.substring(0, 12);
  }

  /// blob → (entries, history, 回合检查点)；坏 blob/未知条目跳过不炸（前向兼容）。
  (List<ChatEntry>, List<WireMessage>, _TurnCheckpoint?) _decodeBlob(String data) {
    if (data.isEmpty) return (const [], const [], null);
    try {
      final obj = jsonDecode(data);
      if (obj is! Map) return (const [], const [], null);
      final rawEntries = obj['entries'];
      final rawHistory = obj['history'];
      final entries = [
        if (rawEntries is List)
          for (final r in rawEntries)
            if (r is Map) chatEntryFromJson(r.cast<String, dynamic>()),
      ].whereType<ChatEntry>().toList();
      final history = [
        if (rawHistory is List)
          for (final m in rawHistory)
            if (_wireShapeOk(m)) (m as Map).cast<String, Object?>(),
      ];
      return (entries, history, _TurnCheckpoint.fromJson(obj['turn']));
    } catch (e) {
      _dlog('[agent] 会话 blob 解码失败(按空会话处理): $e');
      return (const [], const [], null);
    }
  }

  /// #36/#172：恢复 blob 的 history 硬契约——只放行合法线格式形态
  /// （agent_client.dart 工厂函数的三种 role + content 形态校验）。
  /// 伪造的 role:'system'、缺 content 的结构化垃圾一律不入 LLM 上下文；
  /// system 消息每轮现场构造，历史里出现即伪造。
  static bool _wireShapeOk(Object? m) {
    if (m is! Map) return false;
    switch (m['role']) {
      case 'user':
        final c = m['content'];
        return c is String || c is List;
      case 'assistant':
        if (m['content'] is! String) return false;
        final tcs = m['tool_calls'];
        if (tcs == null) return true;
        return tcs is List &&
            tcs.every((tc) => tc is Map && tc['id'] is String);
      case 'tool':
        return m['tool_call_id'] is String && m['content'] is String;
      default:
        return false;
    }
  }

  void _patch({
    List<ChatEntry>? entries,
    bool? busy,
    List<WireMessage>? history,
    String? activeSessionId,
    String? title,
    List<AgentSessionRow>? sessions,
    int? evictedSessions,
  }) {
    if (!mounted) return; // dispose 后静默丢弃（状态已无人监听）
    state = AssistantState(
      entries: entries ?? state.entries,
      busy: busy ?? state.busy,
      history: history ?? state.history,
      activeSessionId: activeSessionId ?? state.activeSessionId,
      title: title ?? state.title,
      sessions: sessions ?? state.sessions,
      evictedSessions: evictedSessions ?? state.evictedSessions,
    );
  }

  List<ChatEntry> _dropTrailingPill(List<ChatEntry> entries) {
    if (entries.isNotEmpty && entries.last is StatusPill) {
      return entries.sublist(0, entries.length - 1);
    }
    return entries;
  }

  Timer? _elapsedTicker;

  /// Top1：busy 期间末位 pill 秒跳；纯内存 tick，不 _persist。
  void _restartElapsedTicker() {
    _elapsedTicker?.cancel();
    _elapsedTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return; // 防止 dispose 后 patch 已销毁的 state
      if (!state.busy || state.entries.isEmpty) return;
      final last = state.entries.last;
      if (last is! StatusPill || last.step == null) return;
      _patch(entries: [
        ...state.entries.sublist(0, state.entries.length - 1),
        StatusPill(last.label,
            step: last.step, elapsedSec: (last.elapsedSec ?? 0) + 1),
      ]);
    });
  }

  void _stopElapsedTicker() => _elapsedTicker?.cancel();

  @override
  void dispose() {
    _stopElapsedTicker();
    super.dispose();
  }

  /// T10/B2-3：建议事件落 entry。每轮展示 2 条（第 3 条起的披露由 loop
  /// 侧发精确剩余数）；引用按本轮图行到达顺序取首个命中行并固定，
  /// 后续新图行不重算，映射不到走「日期+内容」回退。
  Future<void> _appendSuggestion(
      SuggestAction s, int preCount, List<List<String>> imageRows) async {
    final entries = _dropTrailingPill(state.entries);
    final perTurn = [
      for (var i = preCount.clamp(0, entries.length); i < entries.length; i++)
        if (entries[i] is SuggestActionEntry) entries[i],
    ];
    if (perTurn.length >= 2) {
      // 第 3 条起的截断披露由 loop 侧统一发（它才知道本轮精确剩余数），
      // 控制器不再另发一条，免两处口径打架。
      return;
    }
    List<int>? idx;
    for (final row in imageRows) {
      final found = suggestRowIndices(s.photoIds, ImagesRow(row));
      if (found != null) {
        idx = found;
        break;
      }
    }
    final ref = idx != null
        ? fmtSuggestIndices(idx)
        : await _suggestFallbackLabel(s.photoIds);
    _patch(entries: [
      ...entries,
      SuggestActionEntry(
        buildSuggestLine(
            refLabel: ref, albumName: s.albumName, reason: s.reason),
        photoIds: List<String>.from(s.photoIds),
        albumName: s.albumName,
      ),
    ]);
  }

  /// T10 回退标签：映射不到图行时按「日期+内容」（守则7 口径）——日期=
  /// shootTime/createdAt 的年月日；内容=所属簇名（无名退媒介类型）。不
  /// 内部编号（守则7 禁 p/c 编号上屏）。
  Future<String> _suggestFallbackLabel(List<String> ids) async {
    final labels = <String>[];
    for (final id in ids) {
      final m = _db.photoMeta.findById(id);
      final date = m?.shootTime ?? m?.createdAt;
      final datePart = date == null
          ? ''
          : '${date.year}年${date.month}月${date.day}日';
      String? content;
      final cid = _db.clusterDao.clusterOf(id);
      if (cid != null) content = _db.clusterDao.nameOf(cid);
      content ??= m?.modality.label ?? '照片';
      labels.add('$datePart$content');
    }
    if (labels.length > 3) {
      return '${labels.take(3).join('、')} 等 ${labels.length} 张';
    }
    return labels.join('、');
  }

  /// T10：本回合建议行归位到轮末（回复末尾）——模型可能在终报文本前调
  /// 工具，落 entry 时序天然先于气泡；LoopDone 时把本回合（index >=
  /// preCount）的建议行整体移到其余条目之后、「完成」pill 之前。
  List<ChatEntry> _suggestsToTurnEnd(List<ChatEntry> entries, int preCount) {
    final head = preCount.clamp(0, entries.length);
    final turn = entries.sublist(head);
    final sug = [for (final e in turn) if (e is SuggestActionEntry) e];
    if (sug.isEmpty || sug.length == turn.length) return entries;
    return [
      ...entries.sublist(0, head),
      ...[for (final e in turn) if (e is! SuggestActionEntry) e],
      ...sug,
    ];
  }

  /// P8：清扫本回合（index >= [preCount]）加入的全部 StatusPill——含被
  /// ConfirmCard/ImagesRow 顶到中部的 LoopStatus。终态 pill 由调用方在
  /// 清扫后追加。
  List<ChatEntry> _dropTurnPills(int preCount) => [
        for (var i = 0; i < state.entries.length; i++)
          if (i < preCount || state.entries[i] is! StatusPill)
            state.entries[i],
      ];

  /// 卡片与 proposal 匹配（T23）：带 id 走 id 相等（序列化重实例化后
  /// identical 失效）；id 空（测试直插）退回 identical。
  static bool _matches(CleanupProposal a, CleanupProposal b) =>
      a.id.isNotEmpty ? a.id == b.id : identical(a, b);
}

/// 预填输入框状态（详情页「纠正分类」入口用）。
final prefilledPromptProvider = StateProvider<String>((ref) => '');

typedef PendingPhotoReference = ({String sessionId, String photoId});

/// 详情页跳助手的参照（会话 id + 照片 id）：跨 tab 导航后由助手页按会话
/// 一次性消费；异会话不清空，避免切档后旧参照被别的会话劫持。
final pendingPhotoReferenceProvider =
    StateProvider<PendingPhotoReference?>((ref) => null);

/// 按会话取走参照：同会话取值并清空；异会话保留不动；null 原样。
PendingPhotoReference? takePhotoReference(
    WidgetRef ref, String sessionId, {bool allowMismatch = false}) =>
    takePhotoReferenceFrom(ref.read(pendingPhotoReferenceProvider.notifier),
        sessionId, allowMismatch: allowMismatch);

/// 同一逻辑的纯控制器 seam（单测可持 ProviderContainer 的 notifier 直测）。
PendingPhotoReference? takePhotoReferenceFrom(
    StateController<PendingPhotoReference?> controller, String sessionId,
    {bool allowMismatch = false}) {
  final pending = controller.state;
  if (pending == null) return null;
  if (pending.sessionId != sessionId && !allowMismatch) return null;
  controller.state = null;
  return pending;
}

/// photo_id → 512 缩略图 data URI 加载器（原图不出端唯一上云口径，spec §7）。
/// 每次调用点查当前库（非构造快照，A18）；异步读盘 + compute 隔离 base64
/// （A5）；任何失败返回 null——单张跳过不炸 agent loop（A4）。
Future<String?> Function(String) makeThumbLoader(AppDatabase db) {
  return (String id) async {
    try {
      final path = db.photoMeta.thumbPathOfLive(id);
      if (path == null) return null;
      final f = File(path);
      if (!await f.exists()) return null;
      final bytes = await f.readAsBytes();
      final b64 = await compute(base64Encode, bytes);
      return 'data:image/jpeg;base64,$b64';
    } catch (e) {
      _dlog('[makeThumbLoader] photo_id=$id failed: $e');
      return null;
    }
  };
}

final assistantControllerProvider =
    StateNotifierProvider.autoDispose<AssistantController, AssistantState>((ref) {
  final dbAsync = ref.watch(appDatabaseProvider);
  final db = dbAsync.valueOrNull;
  if (db == null) {
    // db 未就绪：禁用态 controller（busy=true + 一条加载提示）
    return _createDisabled();
  }
  final c = AssistantController(db, AgentClient(),
      thumb: makeThumbLoader(db),
      onLibraryWrite: () => ref.read(libraryVersionProvider.notifier).bump(),
      libraryStateReader: () {
        try {
          return libraryStateFact(db, ref.read(ingestControllerProvider),
              ref.read(pipelineControllerProvider));
        } catch (_) {
          return null;
        }
      });
  c.bootstrap(); // 异步恢复最新会话（fire-and-forget，UI 先见空态）
  return c;
});

AssistantController _createDisabled() {
  final c = AssistantController._(
    _NullDb(),
    _NullChannel(),
    () => throw StateError('资料库未就绪'),
  );
  c._patch(entries: [AssistantBubble('资料库加载中…')], busy: true);
  return c;
}

// 禁用态占位：db 未就绪时不真执行，仅展示加载提示。
class _NullDb implements AppDatabase {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NullChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    throw StateError('资料库未就绪');
  }
}

// 测试用空检索（不触发真实检索链路）
class _NoSearch implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      throw StateError('测试不应触发检索');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('测试不应触发图搜图');
}
