/// B7 增量管线：scan 新增照片 → 向量化 → OCR → OCR 向量 →
/// 载体判定（SO 分流三域）→ 簇增量指派 → 事件重建 →
/// 事件索引按 hash 失效重建。
///
/// 触发：相册页进入（ensureAutoSync 已有 MediaStore 监听）后，若
/// 库里存在「无 visual_vec 或无 ocr_meta 行的未删照片」则跑一轮。
/// 幂等：每步 skip-done。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import '../../core/platform/data_sync_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../core/db/photo_tag_dao.dart';
import '../enrich/enrich_controller.dart';
import '../enrich/enrich_budget.dart' show RebuildDrain;
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/media/preprocessor.dart';
import '../../data/media/video_keyframe_extractor.dart';
import '../classify/carrier_service.dart';
import '../classify/cluster_controller.dart';
import '../classify/cluster_service.dart';
import '../classify/domain_cluster.dart';
import '../classify/local_carrier_service.dart';
import '../classify/naming_service.dart';
import '../classify/recluster_policy.dart';
import '../events/event_vlm_controller.dart';
import '../../data/llm/so_client.dart';
import '../dedup/dedup_pre.dart';
import '../events/event_controller.dart';
import '../events/event_index_service.dart';
import '../local_mode/active_mode.dart';
import '../scan/filename_time.dart';
import '../ocr/ocr_controller.dart';
import '../ocr/ocr_vec_controller.dart';
import '../scan/ingest_controller.dart';
import '../scan/modality_recompute.dart';
import '../search/search_controller.dart';
import '../tagger/anchor_tag_classifier.dart';
import '../vector/vectorize_controller.dart';

/// 运行级异常的用户态文案：中文业务原因原样保留，英文技术异常一律
/// 收成中文兜底；技术细节只由 catch 的 debugPrint 留在日志。
@visibleForTesting
String userFacingError(Object e) {
  final text = e.toString();
  return RegExp(r'[\u4e00-\u9fff]').hasMatch(text) ? text : '内部错误，请重试';
}

class PipelineState {
  const PipelineState({
    this.phase = PipelinePhase.idle,
    this.stage = '',
    this.pending = 0,
    this.error,
    this.startedAt,
    this.retryQueued = false,
    this.subDone,
    this.subTotal,
    this.stageElapsedSec = 0,
  });

  final PipelinePhase phase;
  final String stage;
  final int pending;
  final String? error;
  final int? startedAt; // 运行起点 epochMs（P4：ETA 用）；null=未在运行
  /// 扫描中手动 force 重试排队中——扫完自动跑一次，重复点不叠加。
  final bool retryQueued;
  /// T6 段内进度（可为 null=无法计数）；只描述当前 stage，切段即清零。
  final int? subDone;
  final int? subTotal;
  /// T6 当前 stage 已用墙钟秒数；切段归零、失败冻结。
  final int stageElapsedSec;

  PipelineState copyWith({
    PipelinePhase? phase,
    String? stage,
    int? pending,
    int? startedAt,
    bool? retryQueued,
    int? subDone,
    int? subTotal,
    int? stageElapsedSec,
    bool clearSubProgress = false,
  }) =>
      PipelineState(
        phase: phase ?? this.phase,
        stage: stage ?? this.stage,
        pending: pending ?? this.pending,
        error: error,
        startedAt: startedAt ?? this.startedAt,
        retryQueued: retryQueued ?? this.retryQueued,
        subDone: clearSubProgress ? null : (subDone ?? this.subDone),
        subTotal: clearSubProgress ? null : (subTotal ?? this.subTotal),
        stageElapsedSec: stageElapsedSec ?? this.stageElapsedSec,
      );
}

enum PipelinePhase { idle, running, done, error }

/// 手动重试结果三态：排队/真跑/没跑（旧 bool 把三者全压成 false，未来
/// 调用方无法据返回值给准确反馈；fix round 1 MINOR）。
enum ManualRetryOutcome { queued, ran, notRun }

/// CRACK-suspend 内部哨兵：[_beginStage] 在挂起标志置位时抛出，由
/// [_runIfNeededCore] 的 run 级 `on` 分支接住落挂起终态（不走红底错误）。
/// 私有类型，绝不越过控制器边界。
class _PipelineSuspend implements Exception {
  const _PipelineSuspend();
}

/// 增量管线 stage slug → 中文标签（P4：进度透明化）。
/// 键集合=生产管线可能写入的全部 slug（runIfNeeded 各阶段 + DAG 主泳道）。
const Map<String, String> kStageLabels = {
  'dedup1': '粗筛去重',
  'enrich': '智能识别',
  'ocr': '文字识别',
  'vectorize': '生成视觉向量',
  'dedup2': '精确去重',
  'tags': '自动打标',
  'carrier': '载体分流',
  'cluster': '自动分类',
  'recluster': '全量重聚类',
  'face': '人脸识别',
  'modality': '类型重算',
  'naming': '自动命名',
  'events': '事件整理',
  'evtidx': '事件索引',
  'reenrich': '全库重跑识别',
};

/// 无映射返回 null（未知 slug 宁可不显示也别裸英文）。
String? pipelineStageLabel(String slug) => kStageLabels[slug];

/// 主流程阶段序（B7''「第 N/M 步」单真源；CRACK-x3step 裁决=分母=主流程
/// slug 集大小按 HEAD 实测）。runIfNeeded 主链 _beginStage 全部去重 slug
/// 按首达顺序排列；recluster（pre-flight 直赋非 _beginStage）与 face/
/// reenrich（debug 命令面）不入此表=分母之外（无步数、只有中文标签）。
const List<String> kPipelineStageOrder = [
  'dedup1', 'enrich', 'ocr', 'vectorize', 'dedup2', 'tags',
  'carrier', 'cluster', 'modality', 'naming', 'events', 'evtidx',
];

/// 未知 slug（含 recluster/face/reenrich 等分母外阶段）返回 null=不显示步数。
int? pipelineStageIndex(String slug) {
  final i = kPipelineStageOrder.indexOf(slug);
  return i < 0 ? null : i;
}

int get kPipelineStageCount => kPipelineStageOrder.length;

/// 本轮增量漂移计数（2026-11-08 首开死锁修复，首灌豁免窄化）。
/// 仅「启动前无已完成照片」且本轮把 todo 全排干时豁免：首灌全量一次把
/// 计数推过 200 阈值会让下一轮空 todo 再触发全量重聚（C3 复发根因）；
/// 普通增量收尾（含排干）照常计数。负 delta（运行中又入库）钳 0。
int reclusterDriftDelta({
  required int todoBefore,
  required int todoAfter,
  required bool firstIngest,
}) {
  if (firstIngest && todoAfter == 0) return 0;
  return (todoBefore - todoAfter).clamp(0, todoBefore);
}

/// B3-T8：增量指派前的跨模型指纹门（纯函数，可单测）。
///
/// [loaded] = `ClusterDao.loadFingerprints()` 的全量 map（空串=ABSENCE）；
/// [expectedByPrefix] = 本轮按照片侧模型常量 + 载入向量实际长度现算的
/// 三域期望指纹。任一**非空**指纹与期望不同即 mismatch → 一次全量重聚；
/// 空串旧行不在此挡（由 run() 的顺序门先写实），也不因期望表缺该前缀
/// 而被误判。判定结果只有 allow/mismatch 两态，无「看起来像放行」的分支。
@visibleForTesting
({bool allow}) resolveFingerprintGate(
  Map<String, String> loaded,
  Map<String, String> expectedByPrefix,
) {
  for (final e in loaded.entries) {
    if (e.value.isEmpty) continue;
    final expected = expectedByPrefix[e.key[0]];
    if (expected == null || e.value != expected) return (allow: false);
  }
  return (allow: true);
}

class PipelineController extends Notifier<PipelineState> {
  /// 启动期外部作业（缩略图迁移/blockId 迁移）的门闸：runIfNeeded 在开工前
  /// 等它完成，避免与迁移并发写同一 `thumbs/<id>.jpg` 或同一张表。
  static Future<void>? startupGate;

  /// 仅测试用：清掉跨用例泄漏的启动门闸。生产恒不调用。
  @visibleForTesting
  static void resetStartupGate() {
    startupGate = null;
  }

  /// 进程内真在跑标志：唯一能区分「真 running」与「上轮残显」的判据。
  /// 2026-11-09 A6 修复：state.phase 纯内存，进程被冻结/杀后重启或 resumed
  /// 时无法自证是否还在跑；此标志随进程消亡而归 false，正是残显的判据。
  bool _inFlight = false;

  /// #233：本轮是否已记过一次连败。泳道/分支失败当刻 [_recordFailure] 入账
  /// 后，尾段（modality/naming/events/evtidx 无逐段 try）再炸到 run 级 catch
  /// 会二次调它——不挡就一轮烧掉两格连败额度，下次自动跑直接被 failCount>=2
  /// 封顶门暂停。连败口径=「连续失败的轮数」，单轮内多少段失败都只算一格；
  /// 后续调用只把断点 stage 指向最新失败段。每轮起点清零（见
  /// [_runIfNeededCore] 开头）。
  bool _failureRecordedThisRun = false;

  /// 本轮是否已追加过一条 cluster 回落诊断。与 [_failureRecordedThisRun] 同处
  /// 每轮重置；永不改 failCount。仅用于阻止 cluster 阶段「回落诊断+通用错误」
  /// 双写；非 cluster 阶段不受影响。
  bool _clusterDiagAppendedThisRun = false;

  /// T1：本轮尾段是否已决（含本地档跳过）。run 级 finally 只在此 flag
  /// 为 false 时做 best-effort 补建——覆盖挂起/异常/取消的早退路径。
  bool _evtidxTailDoneThisRun = true;

  /// T1：本轮是否允许 evtidx 出站（本地档=false；模式读出前保守=false）。
  bool _evtidxCloudAllowedThisRun = false;

  /// B3-T8：本轮预检已成功做过一次全量重聚时，增量内不再因空质心重复重聚
  /// （真实 recluster 会写实质心；fake 测试假件不写，避免同轮双触发）。
  bool _fingerprintReclusterDoneThisRun = false;

  /// CRACK-suspend（2026-11-14）：后台挂起请求标志。[notePaused] 置位，
  /// 每轮 [_runIfNeededCore] 入场清零。只在 stage 边界（[_beginStage]）
  /// 消费——阶段中途不硬中断（enrich 扇出自有取消闸），边界即停、断点
  /// 保留，回前台的 runIfNeeded 从断点续跑。
  bool _suspendRequested = false;

  /// #14：调试命令（reenrich/reface）与自动管线共用一套入场判据。
  /// 直接置 `_inFlight` 会自锁命令内部的 `runIfNeeded(force:true)`，故单独记
  /// 「命令清表→管线跑完」整段；自动管线的启动门闸等待期也必须入场，
  /// 否则命令会在这段「已入场但尚不可见」的窗口里清掉活管线的表。
  /// 命令重叠=立即拒绝；命令期间的自动触发=等它跑完且不另起一轮。
  /// `_commandDone` 只在 finally 里完成，等待方绝不会在清表未结束时放行。
  bool _pipelineStarting = false;
  bool _commandInFlight = false;
  Completer<void>? _commandDone;

  /// T5 fix round 1：排队重试的补跑正在入场——仅这一次 force 轮豁免扫描
  /// 取消门（用户已明确要求补跑），轮末复位；其他自动/手动 force 不受影响。
  bool _queuedRetryInFlight = false;

  /// T5 fix round 3：排队重试的唯一所有权（同步认领，零 await 窗口）。
  /// 取消终态的两条消费链（done 监听 + scan-terminal 兜底）可能同时看到
  /// retryQueued；败者必须在任何 await 之前原路返回，绝不能进入 finally
  /// 清掉胜者的取消豁免旗标（MAJOR：补跑被取消门吞掉且无人再消费）。
  bool _queuedRetryClaimed = false;
  // ---- T6 stage watchdog（仅观测，不中断）----
  // 计划 caveat（.internal-notes/sdd/2026-11-09-init-robustness/_fix-batch-tasks.md
  // T6）：超时会打断合法长任务（大库 enrich 合法跑数分钟），必须先量出各
  // stage 真机耗时才能定超时常量；真机耗时未测量，本批降级为「只加
  // watchdog 日志、不中断」。_stageWarnAfter 是【告警阈值】而非超时——
  // watchdog 只打日志，绝不取消/跳过任何 stage。
  static const Duration _stageWarnAfter = Duration(minutes: 5);
  // T6：1s tick 同时驱动段内「已用 Ns」；告警仍每 stage 至多一条。
  static const Duration _watchdogInterval = Duration(seconds: 1);
  Timer? _watchdogTimer;
  String? _watchStage; // 当前观测的 stage slug（stage 切换即重置计时）
  DateTime? _watchStageStart; // 该 stage 本次开始时刻
  final Set<String> _watchWarned = <String>{}; // 本轮已告警的 stage（每轮每 stage 至多一条）

  /// 仅测试用：注入观测时钟（null=真实 DateTime.now）。生产恒 null。
  @visibleForTesting
  DateTime Function()? watchdogClock;

  /// 仅测试用：覆写 watchdog tick 间隔（null=30s 生产值；测试用 10ms 间隔
  /// 驱动真 Timer.periodic，避免测试真等 30s）。生产恒 null。
  @visibleForTesting
  Duration? watchdogIntervalOverride;

  /// Q0 B2 测试缝：stage1 全表粗筛的替身（计数/探针）。生产恒 null=真
  /// rebuildMergeStage1；每轮管线恰好调用一次（批级 worker 永不调用）。
  @visibleForTesting
  Future<void> Function(AppDatabase db)? debugStage1Spy;

  /// T1 测试缝：事件索引重建替身（计数/探针）。生产恒 null=真
  /// EventIndexService.rebuild；A2 中间排水不再调用，尾段/早退兜底各至多一次。
  @visibleForTesting
  Future<void> Function()? debugEvtidxRebuild;

  /// 测试缝：载体缺向量诊断行的观察者（生产恒 null=只 debugPrint）。
  @visibleForTesting
  void Function(String line)? debugDiagnoseLineSink;

  /// T6：事件索引批级进度回调（生产=由 _rebuildEventIndexOnce 注入服务）。
  void Function(int done, int total)? _evtidxProgress;

  @override
  PipelineState build() {
    ref.onDispose(_watchdogStop);
    return const PipelineState();
  }

  /// watchdog 单次观测：仅在真在跑且有活跃 stage 时工作；stage 切换重置
  /// 计时；超阈值且本轮未告警过则打一条日志（每轮每 stage 至多一条，
  /// 不逐 tick 刷屏）。只读只打日志，无任何中断路径。
  void _watchdogTick() {
    if (!_inFlight || state.phase != PipelinePhase.running) return;
    final stage = state.stage;
    if (stage.isEmpty) return;
    final now = (watchdogClock ?? DateTime.now)();
    if (stage != _watchStage) {
      _watchStage = stage;
      _watchStageStart = now;
      return;
    }
    final start = _watchStageStart;
    if (start == null) return;
    final elapsed = now.difference(start);
    // T6：每秒刷新段内耗时（纯 UI 观测，不改 phase/stage/pending）。
    final sec = elapsed.inSeconds;
    if (sec != state.stageElapsedSec) {
      state = state.copyWith(stageElapsedSec: sec);
    }
    if (elapsed < _stageWarnAfter) return;
    if (!_watchWarned.add(stage)) return;
    debugPrint('[album-pipeline] watchdog: stage=$stage '
        '已运行 ${elapsed.inSeconds}s 仍未完成（仅告警，不中断）');
    // T6×T20：告警同时持久化进阶段断点（仅多一个 warnedAt 字段，
    // 不动 T20 的断点格式；下一阶段推进自然覆写丢弃）。
    _checkpoint(stage, warnedAt: now);
  }

  void _watchdogStart() {
    _watchStage = null;
    _watchStageStart = null;
    _watchWarned.clear();
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(
        watchdogIntervalOverride ?? _watchdogInterval, (_) => _watchdogTick());
  }

  void _watchdogStop() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
  }

  /// 阶段断点（2026-11-10 T20）：_computeTodoIds 只认 vec/ocr 两个完成标记，
  /// 后段（dedup2…evtidx）没有持久状态——进程在管线中途被杀后，下轮空
  /// todo 会 noop，库永远停在半截。此 key 运行期随阶段推进持续覆写、
  /// done 清除、error 保留（下轮空 todo 据此补跑后段，各阶段幂等）。
  /// 只记「上轮没跑完」，不做逐阶段产物断点（属大改，本任务范围外）。
  /// 写/清失败只记日志，绝不拦管线（fire-and-forget，不在阶段内 await）。
  static const String _stageCheckpointKey = 'pipeline_stage_checkpoint';

  /// 读断点全量 JSON（stage/failCount/lastFailedAt/…）；
  /// 无断点/损坏/读失败一律 null（按真 noop 处理）。
  Future<Map<String, dynamic>?> _readCheckpoint() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_stageCheckpointKey);
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (e) {
      debugPrint('[album-pipeline] checkpoint 读失败（$e）');
      return null;
    }
  }

  /// 断点写入串行链：阶段推进 / 失败计数 / 清除都是 fire-and-forget，
  /// 串行化保证后写者不会用旧读数覆掉先写者的 failCount。
  Future<void> _checkpointChain = Future<void>.value();

  // ---- P2-T4 逐阶段秒表（仅观测，绝不阻断管线）----
  // 记录每阶段的墙钟耗时，管线收尾时 debugPrint 一行中文摘要并持久化到
  // checkpoint SP 的 'durations' 键（仅保留最近一轮，覆写式无无限增长）。
  // 计时失败只吞异常不打断管线。
  DateTime? _stageEnteredAt;
  final Map<String, double> _stageDurations = <String, double>{};
  static const String _stageDurationsKey = 'pipeline_stage_durations';

  /// T7：有界最近阶段错误（最多 5 条，只存 stage slug + 固定中文原因 +
  /// 时间；绝不写照片名/OCR 原文/路径）。
  static const String _recentErrorsKey = 'pipeline_recent_errors';
  static const int _recentErrorsMax = 5;

  /// #118 残余（2026-11-13）：reface 清人脸三表后、ocr_meta DELETE 前进程
  /// 被杀的持久痕迹。下次 runIfNeeded 消费它补完 ocr 清表（todo 随即覆盖
  /// 全库 → 整库重跑自动恢复人脸链），消费即除名。
  static const String _refacePendingKey = 'pipeline_reface_pending';

  Future<void> _enqueueCheckpoint(Future<void> Function() action) {
    final next = _checkpointChain.then((_) => action());
    // 链上的写点自身已吞错；这里保证后续写点不被前一笔失败阻断。
    _checkpointChain = next.catchError((_) {});
    return next;
  }

  /// [warnedAt]（T6 watchdog）/ [pausedAt]（T8 切后台记录）为可选附带字段；
  /// 下一阶段推进即覆写丢弃。[failCountIncrement] 在写入时刻读旧值 +1，
  /// 避免 fire-and-forget 的旧读数把连续失败次数抹掉。
  Future<void> _writeCheckpoint(
    String stage, {
    DateTime? warnedAt,
    DateTime? pausedAt,
    int? failCount,
    int failCountIncrement = 0,
    DateTime? failedAt,
  }) async {
    try {
      final old = await _readCheckpoint();
      final prevCount = old?['failCount'] is int ? old!['failCount'] as int : 0;
      final prevFailedAt =
          old?['lastFailedAt'] is int ? old!['lastFailedAt'] as int : null;
      final prefs = await SharedPreferences.getInstance();
      final runId = state.startedAt ?? DateTime.now().millisecondsSinceEpoch;
      await prefs.setString(
          _stageCheckpointKey,
          jsonEncode({
            'stage': stage,
            'startedAt': runId,
            'runId': runId,
            'failCount': failCount ?? prevCount + failCountIncrement,
            if (failedAt != null || prevFailedAt != null)
              'lastFailedAt':
                  failedAt?.millisecondsSinceEpoch ?? prevFailedAt,
            if (warnedAt != null)
              'warnedAt': warnedAt.millisecondsSinceEpoch,
            if (pausedAt != null)
              'pausedAt': pausedAt.millisecondsSinceEpoch,
          }));
    } catch (e) {
      debugPrint('[album-pipeline] checkpoint 写失败（$e）');
    }
  }

  /// 阶段进入：记录进入时刻（P2-T4 秒表）。
  void _stageEnter() {
    _stageEnteredAt = DateTime.now();
    state = state.copyWith(
        subDone: null, subTotal: null, stageElapsedSec: 0,
        clearSubProgress: true);
  }

  /// 阶段退出：记录耗时到 _stageDurations（P2-T4 秒表）。
  void _stageExit(String stage) {
    final entered = _stageEnteredAt;
    if (entered == null || stage.isEmpty) return;
    final duration = DateTime.now().difference(entered).inMilliseconds / 1000.0;
    _stageDurations[stage] = duration;
    _stageEnteredAt = null;
  }

  /// 阶段切换（P2-T4 秒表）：退出前阶段 + 进入新阶段。
  /// 替代 `state = state.copyWith(stage: 'xxx'); _checkpoint('xxx');` 模式。
  ///
  /// CRACK-suspend（2026-11-14）：这里是全部阶段边界的唯一入口，挂起检查
  /// 集中于此。标志置位时在进入新阶段**之前**停住：断点保留已完成阶段名
  ///（附 pausedAt），终态走 idle（非红底错误），抛哨兵由 run 级接住收尾。
  /// 边界生效——阶段中途不中断，如实注释（用户切后台后当前阶段照常收尾，
  /// 不再烧下一阶段的配额；回前台 runIfNeeded 从断点续跑）。
  void _beginStage(String name) {
    if (_suspendRequested) {
      final doneStage = state.stage;
      _stageExit(doneStage);
      state = const PipelineState(phase: PipelinePhase.idle, stage: '');
      _checkpoint(doneStage.isEmpty ? 'start' : doneStage,
          pausedAt: DateTime.now());
      debugPrint('[album-pipeline] 后台挂起：阶段边界停止于 '
          '${doneStage.isEmpty ? 'start' : doneStage}');
      throw const _PipelineSuspend();
    }
    _stageExit(state.stage);
    state = state.copyWith(stage: name);
    _checkpoint(name);
    _stageEnter();
  }

  /// 打印本轮各阶段耗时摘要（P2-T4）。
  void _printStageSummary() {
    if (_stageDurations.isEmpty) return;
    final parts = _stageDurations.entries
        .map((e) => '${e.key}=${e.value.toStringAsFixed(1)}s')
        .join(' ');
    final total = _stageDurations.values.fold<double>(0, (a, b) => a + b);
    debugPrint('[album-pipeline] 本轮耗时 $parts total=${total.toStringAsFixed(1)}s');
  }

  /// 持久化本轮耗时到 SP（P2-T4，fire-and-forget，失败只记日志）。
  void _persistStageDurations() {
    if (_stageDurations.isEmpty) return;
    unawaited(_enqueueCheckpoint(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            _stageDurationsKey, jsonEncode(_stageDurations));
      } catch (e) {
        debugPrint('[album-pipeline] 耗时持久化失败（$e）');
      }
    }));
  }

  /// 读上轮耗时（测试/诊断用，生产不调用）。
  @visibleForTesting
  Future<Map<String, double>?> readStageDurations() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_stageDurationsKey);
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return decoded.map((k, v) => MapEntry(k, (v as num).toDouble()));
    } catch (e) {
      debugPrint('[album-pipeline] 耗时读失败（$e）');
      return null;
    }
  }

  void _checkpoint(String stage, {DateTime? warnedAt, DateTime? pausedAt}) {
    unawaited(_enqueueCheckpoint(
        () => _writeCheckpoint(stage, warnedAt: warnedAt, pausedAt: pausedAt)));
  }

  /// 失败落痕：stage 保持出错阶段，failCount+1、lastFailedAt 覆写。
  /// run 级 catch 与尾段部分失败共用这一条，口径不漂移。
  /// #233：run 内去重——本轮已记过一次则只把断点 stage 指到最新失败段，
  /// failCount 不再 +1（连败按轮计，不按段计）。
  void _recordFailure(String stage) {
    final alreadyRecorded = _failureRecordedThisRun;
    _failureRecordedThisRun = true;
    unawaited(_enqueueCheckpoint(() async {
      await _writeCheckpoint(stage,
          failCountIncrement: alreadyRecorded ? 0 : 1,
          failedAt: DateTime.now());
      // 在 closure 执行时读：同轮先入队的诊断对本轮任意顺序的失败生效。
      if (stage == 'recluster' && _clusterDiagAppendedThisRun) return;
      await _appendRecentError(stage);
    }));
  }

  /// T7 测试缝：走与生产 _recordFailure 完全同一条落盘链（含连败去重），
  /// 供错误环形截断单测；生产恒不调用。
  @visibleForTesting
  void recordFailureForTest(String stage) => _recordFailure(stage);

  /// 环形截断的最近错误落盘（T7）；失败只记日志，不拦管线。
  Future<void> _appendRecentError(String stage, {String reason = '本段执行失败'}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_recentErrorsKey);
      final list = <Map<String, dynamic>>[];
      if (raw != null) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final e in decoded.take(_recentErrorsMax)) {
            if (e is Map<String, dynamic>) list.add(e);
          }
        }
      }
      list.add({
        'stage': stage,
        'reason': reason,
        'at': DateTime.now().millisecondsSinceEpoch,
      });
      while (list.length > _recentErrorsMax) {
        list.removeAt(0);
      }
      await prefs.setString(_recentErrorsKey, jsonEncode(list));
    } catch (e) {
      debugPrint('[album-pipeline] 最近错误落盘失败（$e）');
    }
  }

  /// 云端聚类回落诊断：复用 T7 同一 SP 键与 FIFO 上限，只写固定中文类别/状态码，
  /// 不写 URL/token/id。由 cluster_controller 的 onFallback 回调注入（禁反向 import 成环）。
  /// 每轮至多一条诊断，首次调用在入队前同步置位；不改 failCount/连败 flag。
  void recordClusterFallback(int code, String category) {
    if (_clusterDiagAppendedThisRun) return;
    _clusterDiagAppendedThisRun = true;
    unawaited(_enqueueCheckpoint(() => _appendRecentError('cluster',
        reason: code == 0
            ? '云端聚类回落：$category→本机'
            : '云端聚类回落：HTTP $code ($category)→本机')));
  }

  /// 仅测试用：旧同容器连续回调断言在每次调用前清诊断去重旗标。
  @visibleForTesting
  void resetClusterDiagFlagForTest() {
    _clusterDiagAppendedThisRun = false;
  }

  /// 测试/诊断读取最近错误（T7）；损坏或不可读一律空列表。
  @visibleForTesting
  Future<List<Map<String, dynamic>>> readRecentErrors() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_recentErrorsKey);
      if (raw == null) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .take(_recentErrorsMax)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// 手动重试：连败计数归零，lastFailedAt 保留供追溯。
  ///
  /// race-lens F5（2026-11-10）：读也在串行链内做（对齐
  /// [_restoreReenrichMarker]）。原来链外读——读与写之间若有
  /// notePaused/watchdog 的写点先落盘，会被这份陈旧读数覆掉。
  Future<void> _resetFailureCount() async {
    await _enqueueCheckpoint(() async {
      final cp = await _readCheckpoint();
      if (cp == null) return;
      await _writeCheckpoint(
          (cp['stage'] as String?) ?? state.stage, failCount: 0);
    });
  }

  /// reenrich 失败收尾：把断点 stage 标回 'reenrich'（保留 failCount）。
  void _restoreReenrichMarker() {
    unawaited(_enqueueCheckpoint(() async {
      final cp = await _readCheckpoint();
      if (cp == null) return;
      await _writeCheckpoint('reenrich',
          failCount: cp['failCount'] is int ? cp['failCount'] as int : null);
    }));
  }

  /// 清断点并**等待落盘**（A-m5）：此前 fire-and-forget，进程在 remove 往返
  /// 之间被杀会留下 `stage='evtidx'` 的假断点，下次启动空 todo 仍补跑一遍
  /// 全尾段（命名 LLM / VLM / evtidx 嵌入各一次）并显示「上次整理未完成」。
  /// 返回是否确认清除成功（#226）：remove 返 false 或抛异常（存储压力下可
  /// 持续失败）时调用方不得把本轮报成 done——假断点每轮补跑全尾段且用户
  /// 无从得知，必须如实上报（done 与清除成功绑定，见唯一调用点）。
  Future<bool> _clearCheckpoint() async {
    var ok = false;
    await _enqueueCheckpoint(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        ok = await prefs.remove(_stageCheckpointKey);
        if (!ok) {
          debugPrint('[album-pipeline] checkpoint 清除未生效（remove=false）');
        }
      } catch (e) {
        debugPrint('[album-pipeline] checkpoint 清除失败（$e）');
      }
    });
    return ok;
  }

  /// 等待已排队的全部断点写落地。run 级退出路径调用：否则 `_recordFailure`
  /// 的写可能在 `runIfNeeded` 返回之后才落盘，把调用方随后的状态覆盖掉
  /// （in_flight_guard 用例即由此暴露）。
  Future<void> _flushCheckpoints() => _checkpointChain;

  /// 上轮中断的阶段名；无断点/损坏/读失败/未知 slug 一律返 null（按真 noop 处理）。
  ///
  /// A-M3：此前只做 `cp?['stage'] as String?`，任何「JSON 合法但语义是垃圾」
  /// 的值都会放行——空串、`123`（as 会抛，被 _readCheckpoint 的 catch 兜）、
  /// 未来版本改格式留下的旧键、手改 prefs 的垃圾值。放行的代价是整条收费
  /// 尾段（命名 LLM 批 + VLM 看图 + evtidx 嵌入）无条件重跑一轮，而设置页
  /// 对空串是主动隐藏的（两个消费点口径不一致）。
  ///
  /// 白名单必须含 `'start'`：每轮开工第一件事就是 `_checkpoint('start')`，
  /// 它不在 [kStageLabels]（没有中文名可显示），但**是真实的中断点**
  /// （刚开工就被杀）。只按 kStageLabels 判会把最常见的中断判成「无断点」，
  /// 自愈链直接断掉。
  static bool isKnownCheckpointStage(String stage) =>
      stage == 'start' || kStageLabels.containsKey(stage);

  Future<String?> _interruptedStage([Map<String, dynamic>? checkpoint]) async {
    final cp = checkpoint ?? await _readCheckpoint();
    final stage = cp?['stage'];
    if (stage is! String || !isKnownCheckpointStage(stage)) {
      if (stage != null) {
        debugPrint('[album-pipeline] 断点 stage 不可识别（$stage），按无断点处理');
      }
      return null;
    }
    return stage;
  }

  /// 取库句柄，失败即转成可上报的 error 相位（2026-11-10 探针裁定）。
  ///
  /// 此前三条入口各自裸 `await ref.read(appDatabaseProvider.future)`：
  /// runIfNeeded 的它落在**只有 finally 没有 catch** 的外层 try 里，异常直接逃出
  /// 调用方（相册页/回前台钩子）成为未处理异步错误——既不落 error 相位，也就
  /// 不显示失败横幅；reenrich/reface 更是在自己的 try 之外。库打不开时用户看到
  /// 的是「什么都没发生」。统一走本方法，把可预期的 DB 打开失败变成一条正常
  /// 失败路径（T10 的失败横幅由此可达）。
  Future<AppDatabase?> _tryOpenDb() async {
    try {
      final db = await ref.read(appDatabaseProvider.future);
      // 切档后旧句柄不得参与回填、清表或任何管线阶段。
      final expectedFileName = await ActiveModePrefs.dbFileName();
      if (db.fileName != expectedFileName) {
        throw StateError('本地/云端模式已切换，请重启 App 后再试');
      }
      return db;
    } catch (e) {
      // 与 runIfNeeded 的 run 级 catch 同形（stage/pending 全保留，startedAt
      // 清零=未在运行）。不能用 copyWith：它不收 error（恒 this.error，会把
      // 旧错冒充新错）——中文业务原因照旧可见，英文技术串只进日志。
      state = PipelineState(
          phase: PipelinePhase.error,
          stage: state.stage,
          pending: state.pending,
          error: userFacingError(e));
      debugPrint('[album-pipeline] 库打开失败: $e');
      return null;
    }
  }

  /// 所有清表入口共用：同步占坑，跨任何 await 与清表动作都保持可见。
  bool _commandBusy() =>
      _inFlight || _pipelineStarting || _commandInFlight;

  /// #14 共用清表与重跑主体。调用者已持有命令锁，[wipeFace] 决定 reface
  /// 额外清三张人脸表；内部管线走 [_runIfNeededCore] 显式绕过入口门。
  Future<String> _reenrichCore(AppDatabase db, {required bool wipeFace}) async {
    // #14：入口检查之后还跨了 `_tryOpenDb()`；任何清表动作（含 reface 的人脸
    // 三表）之前再复查一次自动管线是否刚入场，避免 pending gate 窗口里
    // 「先清表、再回 busy」。本函数执行时命令锁已在握，故不复查自身。
    if (_inFlight || _pipelineStarting) return 'busy';
    if (wipeFace) {
      // #118 残余（2026-11-13）：清人脸三表后若在下方 ocr_meta DELETE 前
      // 被杀，云档 todo 只看 ocr 行、不知人脸缺口 → face 泳道永不重跑，
      // 人物横滑栏静默清空。清表前先落 reface 专用标记（**必须 await**，
      // 同 race-lens F2 理由：fire-and-forget 会先清表再落盘）；消费点在
      // [_runIfNeededCore]（补完 ocr 清表）。写失败只记日志——与断点
      // 写同款吞错，风险窗口仅「清表到 DELETE」的秒级间隙。
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_refacePendingKey, true);
      } catch (e) {
        debugPrint('[album-pipeline] reface 标记写入失败（$e）');
      }
      db.faceDao.wipe();
      debugPrint('[album-pipeline] reface: face tables wiped');
    }
    final wasPhoto = db.photoMeta
        .listAll()
        .any((m) => m.modality.name == 'photo' && !m.deleted);
    // 空库不写断点（race-lens F8，2026-11-10）：旧代码 reenrich 恒不写断点，
    // 空库 reenrich → 空 todo+无断点 → noop，回报「noop（库为空）」。新版
    // 无条件写断点会让空 todo 分支按「有断点」补跑整条后段并回报 done，
    // 把 T2 的四态回报绕过去。空库时 DELETE 本就无物可删，直接跳过。
    final hasPhotos = db.photoMeta.listAll().isNotEmpty;
    // 清表前先落断点：进程若在清表后、跑完前被杀，库里 OCR 行已全丢却
    // 无任何持久痕迹。复用 T20 断点（成功由 runIfNeeded 的 done 清除）。
    // **必须 await**（race-lens F2）：fire-and-forget 会先执行 DELETE 再
    // 落盘，进程在这窗口被杀就既没表也没断点，恰是这段要防的局面。
    // checkpoint 后的复查只覆盖「落盘返回 → OCR DELETE」这段同步
    // 窗口。初检到此还跨了 `_tryOpenDb()` 与 checkpoint await 两处挂起点，
    // 那段由 `_pipelineStarting`（自动管线）与 `_commandInFlight`（并发命令）
    // 两道入场门接管——别把「无 await」写成覆盖全流程的不变式。
    if (hasPhotos) {
      await _enqueueCheckpoint(() => _writeCheckpoint('reenrich'));
    }
    if (_inFlight || _pipelineStarting) return 'busy';
    db.db.execute('DELETE FROM ocr_meta');
    // #228：清表后作废长持 SearchService 的检索控制器——其内 query 向量/
    // 意图/OCR 文本快照等缓存随实例重建，下轮检索从当前库读，不再命中
    // 清表前的旧快照（助手/诊断两条 SearchService 通道，不碰 search_service.dart）。
    ref.invalidate(albumSearchControllerProvider);
    debugPrint('[album-pipeline] reenrich: ocr_meta wiped');
    // 清表后库非空则 todo 必非空——false 只能是错误/busy 竞态，
    // 如实归因（2026-10-17 故障窗实锤：尾步失败被误报「库为空」）。
    // 显式人工命令 = 手动继续语义：force 绕过连败封顶门（否则刚清完表就被
    // 上一轮遗留的 failCount≥2 挡回去，库里 OCR 行全空却不再自动跑）。
    final ok = await _runIfNeededCore(force: true);
    if (!ok && hasPhotos) {
      // 清表后没跑完：断点 stage 标回 reenrich（runIfNeeded 各阶段会
      // 覆写它），否则下次启动只看到某个普通阶段中断，不知道 OCR 表已空。
      _restoreReenrichMarker();
      // #389：标记必须等落盘——_runIfNeededCore 的 finally 已把旧链刷完，
      // 此处入队若不等，进程在返回与写盘之间被杀就丢了「ocr_meta 已清」
      // 的持久痕迹，调用方读断点也读不到。
      await _flushCheckpoints();
    }
    if (ok) return wipeFace ? 'reface done' : 'reenrich done';
    if (!hasPhotos) {
      return wipeFace && !wasPhoto ? 'noop（无实拍照片）' : 'noop（库为空）';
    }
    if (state.phase == PipelinePhase.error) return 'failed: ${state.error}';
    return 'busy';
  }

  /// 命令入口同步拿锁；finally 无条件释放并唤醒等待中的自动触发。
  /// 启动门闸不能被共用核心的显式绕过顺带绕掉：迁移与管线共用 DB/thumbs，
  /// 必须在任何清表/读缩略图之前等它跑完（与 [runIfNeeded] 同款吞错）。
  Future<String> _runCommand(AppDatabase? db, {required bool wipeFace}) async {
    try {
      // 空库句柄也必须走 finally：否则命令锁永久占坑，自动触发也永久排队。
      if (db == null) return 'failed: 资料库打不开';
      final gate = startupGate;
      if (gate != null) {
        try {
          await gate;
        } catch (e) {
          debugPrint('[album-pipeline] 启动门闸失败，继续管线: $e');
        }
      }
      return await _reenrichCore(db, wipeFace: wipeFace);
    } finally {
      _commandInFlight = false;
      final done = _commandDone;
      _commandDone = null;
      if (done != null && !done.isCompleted) done.complete();
    }
  }

  /// #14：两个清表命令只差是否清人脸三表；同步拿锁后才跨 `_tryOpenDb()`。
  /// 不复用 runIfNeeded(force:true) 的入口门（命令锁会自锁），改由共用核心
  /// 显式调用 [_runIfNeededCore]。
  Future<String> _command({required bool wipeFace}) async {
    if (_commandBusy()) return 'busy';
    _commandInFlight = true;
    _commandDone = Completer<void>();
    return _runCommand(await _tryOpenDb(), wipeFace: wipeFace);
  }

  Future<String> reenrich() => _command(wipeFace: false);

  /// 调试：全库重跑人脸（阈值标定/换模型）。2026-10-20 Task 3b：人脸并入 enrich
  /// 主链，语义=清 face/person/face_meta 三表后再全库重跑 enrich（三班扇出）。
  Future<String> reface() => _command(wipeFace: true);


  /// 计算待处理照片列表（H1：无 visual_vec ∪ 无 OCR 完成行
  /// （status IN done/imported，failed/pending_long_image 须重试））。
  /// 提取为纯函数以便复用，避免重复计算逻辑（2026-10-26 recluster 计数修）。
  List<String> _computeTodoIds(AppDatabase db) {
    final vecIds = db.visualVec.loadIds();
    // 完成口径与断点续跑一致（OcrMetaDao.donePhotoIds）：raw SELECT 会把
    // failed 行也当完成 → OCR 失败一次的照片 todo 永空、永久饿死
    // （2026-11-09 T18 修）。
    final ocrIds = db.ocrMeta.donePhotoIds();
    return [
      for (final m in db.photoMeta.listAll())
        if (!vecIds.contains(m.id) || !ocrIds.contains(m.id)) m.id,
    ];
  }

  /// T8+CRACK-suspend：切后台先落断点痕迹（pausedAt），并置挂起标志——
  /// 管线在**当前阶段收尾后**于下一个 stage 边界停住（[_beginStage] 消费
  /// [_suspendRequested]），不再在后台烧下一阶段的配额；回前台的
  /// runIfNeeded（album_page resumed 通道）入场清标志并从断点续跑。
  /// 仅在管线真在跑时落盘，避免空闲态写出幻影断点让下次启动误重跑。
  ///
  /// race-lens F4（2026-11-10）：state.stage 为空时直接跳过（镜像
  /// [_watchdogTick] 的守卫）。窗口=runIfNeeded 置 running(stage='') 之后、
  /// 首个阶段写点之前（跨 `_healBrokenThumbs` 的全库 IO，数千行实打实数秒）
  /// ——此时落盘会写出 `{stage:''}` 并覆掉在位断点的 stage 名。挂起标志
  /// 不受此窗口影响（无 stage 可记也要停：首个 [_beginStage] 边界兜底）。
  void notePaused() {
    if (!_inFlight) return;
    _suspendRequested = true;
    if (state.stage.isEmpty) return;
    _checkpoint(state.stage, pausedAt: DateTime.now());
    debugPrint('[album-pipeline] paused 记录：stage=${state.stage}'
        '（本轮阶段收尾后挂起）');
  }

  /// 手动重试的摄入门判据（纯函数，便于 gate 逻辑单测）：
  /// 扫描/同步进行中=true；其余=false（非扫描态行为不变）。
  /// Q0（2026-11-21）：门只拦**整轮**管线；页级批 enrich 走 EnrichController
  /// 的专用批入口（不经 runIfNeeded/单飞），因此天然被放行——已提交页的
  /// 照片可立即搜索，而 dedup1/全局尾段仍严格等扫描结束。
  @visibleForTesting
  static bool retryNeedsQueue(IngestState ingest) =>
      ingest.phase == IngestPhase.scanning || ingest.syncing;

  /// 手动 force 重试入口。扫描/同步中只排队一次并给中文反馈，
  /// 扫完由 [runAfterIngest] 自动补跑一次；非扫描态行为与原 force 完全一致。
  Future<ManualRetryOutcome> requestManualRetry() async {
    if (retryNeedsQueue(ref.read(ingestControllerProvider))) {
      if (!state.retryQueued) {
        state = state.copyWith(retryQueued: true);
        debugPrint('[album-pipeline] 手动重试已排队：扫描结束后自动执行');
      }
      return ManualRetryOutcome.queued;
    }
    return await runIfNeeded(force: true)
        ? ManualRetryOutcome.ran
        : ManualRetryOutcome.notRun;
  }

  /// 摄入完成（全量扫描 done / 增量同步收尾）后消费排队重试。
  /// 只在真正有排队时起跑；起跑成功才清旗标，保证恰好一次（重复 done
  /// 事件/多处监听不会双跑）。无排队时原自动触发链照旧。
  Future<bool> runAfterIngest() async {
    if (!state.retryQueued) return runIfNeeded();
    return _runQueuedRetry();
  }

  Future<bool> _runQueuedRetry() async {
    // 同步认领：本方法两处消费者入口都可达，且 runIfNeeded 的启动门/命令锁
    // 都含 await；必须先判后占，败者不带走任何共享旗标。
    if (_queuedRetryClaimed) return false;
    _queuedRetryClaimed = true;
    _queuedRetryInFlight = true;
    try {
      debugPrint('[album-pipeline] 执行排队的手动重试');
      // fix round 2：旗标由摄入门（_runIfNeededCore）确认放行时清除——
      // 终态与补跑的 resync 尾段先后到达时，摄入可能仍是 syncing；提前清
      // 旗标会让用户重试在门处被挡后静默丢跑（消费点移至唯一放行处）。
      return await runIfNeeded(force: true);
    } finally {
      _queuedRetryClaimed = false;
      _queuedRetryInFlight = false;
    }
  }

  /// 扫描失败/取消终态：无 done 监听，排队重试只能从这里消费。旗标为空时
  /// 严格 no-op（done/同步终态的自动触发仍走 [runAfterIngest] 原通道），
  /// 避免给成功扫描多加一次触发；吞掉同步种子错误，终态不被管线拖垮。
  Future<void> consumeQueuedRetryOnScanTerminal() async {
    if (!state.retryQueued) return;
    debugPrint('[album-pipeline] 执行排队的手动重试（扫描异常终态）');
    try {
      await _runQueuedRetry();
    } catch (e) {
      debugPrint('[album-pipeline] 排队重试执行失败: $e');
    }
  }

  /// 入口：有增量才跑（幂等）。返回是否执行了管线。
  /// [force] 仅手动重试入口传入：清零连续失败计数，绕过自动暂停门；
  /// 扫描态改排队（T5）。排队补跑额外豁免扫描取消门（用户已明确要求补跑，
  /// 否则旗标消费后静默丢跑，fix round 1 M2）；interrupted 门不豁免
  /// （进程被杀的残缺库必须先续扫）。
  /// #14：与调试命令共用入场判据；命令进行中的自动触发等它跑完，不另起
  /// 一轮（命令本身已跑过 force 全链，再跑一次纯烧配额）。
  Future<bool> runIfNeeded({bool force = false}) async {
    if (_commandInFlight) {
      await _commandDone?.future;
      return false;
    }
    if (_inFlight || _pipelineStarting) return false;
    _pipelineStarting = true;
    try {
      // 启动期两处迁移与管线共用 DB/thumbs 路径；等它们跑完再碰任何文件。
      // 迁移失败不永久挡住管线（各自已吞错，这里再兜一层）。
      final gate = startupGate;
      if (gate != null) {
        try {
          await gate;
        } catch (e) {
          debugPrint('[album-pipeline] 启动门闸失败，继续管线: $e');
        }
      }
      if (_commandInFlight) {
        await _commandDone?.future;
        return false;
      }
      return await _runIfNeededCore(force: force);
    } finally {
      _pipelineStarting = false;
    }
  }

  /// 管线本体；[runIfNeeded] 与持有命令锁的 [_reenrichCore] 唯一共用入口。
  /// 调用者必须已在任何 await 之前完成入场判据的置位。
  Future<bool> _runIfNeededCore({bool force = false}) async {
    // 真在跑优先挡住：_inFlight 随进程存活，是唯一能区分真 running 与
    // 上轮冻结/杀进程残显的判据；三处 busy 门均读它（任务级三问 busy 不打断）。
    if (_inFlight) return false;
    // scanbar-ux T2 中央摄入门：摄入占用中（全量扫描 scanning / 增量同步
    // syncing）不自动起跑管线，扫/同步完成由各自终态通道再触发（增量收尾
    // 的补触发见 ingest_controller 饿死补救；全量 done 见 album_page 监听）。
    // 一处覆盖全部自动触发点——设备实证触发源=pause 侧生命周期，门查摄入
    // 状态而非触发来源。手动 force 也受此门：扫描/同步中由
    // requestManualRetry 排队，扫完经 runAfterIngest 再跑（T5，2026-11-21）。
    final ingest = ref.read(ingestControllerProvider);
    if (retryNeedsQueue(ingest)) {
      debugPrint('[album-pipeline] runIfNeeded 跳过：摄入进行中'
          '（phase=${ingest.phase.name}, syncing=${ingest.syncing}）');
      return false;
    }
    // 排队重试的唯一旗标消费点：摄入门已放行、确认真开跑。扫描终态的
    // resync 尾段抢先置 syncing 时本次被门挡回、旗标保留，由 sync 收尾
    // 再消费，用户显式重试不丢（fix round 2 MAJOR）。
    if (_queuedRetryInFlight && state.retryQueued) {
      state = state.copyWith(retryQueued: false);
    }
    _inFlight = true;
    // T4：管线开始运行，启动前台服务保进程。
    unawaited(DataSyncService.start());
    // CRACK-suspend：挂起标志只对置位时的那一轮生效——入场清零，回前台
    // 的续跑轮不被上轮残留标志在首个边界就停掉。
    _suspendRequested = false;
    _stageDurations.clear(); // P2-T4：每轮清空秒表
    _failureRecordedThisRun = false; // #233：连败去重每轮重置
    _clusterDiagAppendedThisRun = false; // 每轮 cluster 诊断独立去重
    _evtidxTailDoneThisRun = false; // T1：早退兜底仅在尾段未决时补建
    _evtidxCloudAllowedThisRun = false; // 模式读出前保守禁止出站
    _fingerprintReclusterDoneThisRun = false;
    _watchdogStart();
    try {
      // force 只来自手动重试钮：先清零连败计数（保留 lastFailedAt），
      // 再决定是否继续；链串行保证后续阶段写点读到的是 0。
      if (force) await _resetFailureCount();
      // 残态清扫：phase==running 但不在跑 = 上轮被冻结/杀进程留下的残显。
      // 直接构造重置（非 copyWith，理由同下）。
      if (state.phase == PipelinePhase.running) {
        debugPrint('[album-pipeline] 清扫上轮残显 running(stage=${state.stage})');
        state = const PipelineState(phase: PipelinePhase.idle, stage: '');
      }

      // T6: 扫描取消后跳过自动 enrich；此早退发生在任何 state 写点之前，
      // 不产生常驻 running（return 路径审计，现状无害）。
      // T21: 该标记只在取消当轮有效，非永久——过期点有二：onAppResumed
      // （回前台清除，ingest_controller）与下次 startFullScan（全新 state
      // 归零 lastResult）。取消终态落在 phase=done（非 scanning），故本门
      // 不能用 phase 区分「刚取消/久远取消」；靠清除点过期。此前 copyWith
      // 清不掉该标记，一次取消曾让本进程此后每次 runIfNeeded 都早退。
      // 唯一豁免=用户扫描中显式排队、扫描终态已消费旗标的补跑：它已获明确
      // 授权，不能因这个自动门静默丢跑（fix round 1 M2）。
      // interrupted 门保留：扫描被杀后的残缺库仍需用户显式续扫，不借排队补跑
      // 绕过（与 10-14 后台重进残缺库 enrich 事故同一条红线）。
      final ingestState = ref.read(ingestControllerProvider);
      // H3（2026-11-10 手测）：清后台重进直接 enrich 残缺库——上次扫描被杀后
      // interrupted=true，此时应等用户点「继续扫描」，不自动开跑管线。
      if (ingestState.interrupted == true) {
        debugPrint('[album-pipeline] runIfNeeded 跳过：上次扫描被中断，等用户续扫');
        return false;
      }
      if (ingestState.lastResult?.cancelled == true && !_queuedRetryInFlight) {
        debugPrint('[album-pipeline] 扫描已取消，跳过自动 enrich');
        return false;
      }

      final db = await _tryOpenDb();
      if (db == null) return false;

      // #230：开工前飞行检查（文件名回填/todo 计算/断点门）统一兜错误
      // 终端——此前这段在 run 级 catch 的内层 try 之外，DB 损坏等异常
      // 直接逃出 _runIfNeededCore 成未处理异步错误（不落 error 相位、
      // 无断点痕迹、调用方拿到裸异常）。包进本 try 后与 run 级 catch
      // 同形落错误终态。
      var todoBefore = <String>[];
      var firstIngest = false;
      // Q0 B2r3：流会话空 todo 放行标志，声明在 wrap 外供 dedup1 段消费。
      var streamDedupDue = false;
      // B5-3 提前读 activeLocal（早重聚豁免+本地尾段复用）；声明在 wrap
      // 外——尾段（命名/evtidx 本地门）在 wrap 之后仍消费。
      bool activeLocal = false;
      try {
        // B5-1 文件名时间恢复回填遍（架构契约 v18 式，每轮幂等）。
        recoverFilenameTimes(db);

        // 读失败由统一偏好入口保守选本地，不能在此重新放行云端。
        activeLocal = await ActiveModePrefs.current() == ActiveMode.local;
        _evtidxCloudAllowedThisRun = !activeLocal;

        // #118 残余消费（2026-11-13）：上次 reface 清了人脸三表却在
        // ocr_meta DELETE 前被杀 → 这里补完清表，todo 随即覆盖全库，
        // 整库重跑自动恢复人脸链。消费即除名：ocr_meta 已空后普通 todo
        // 判据接管自愈，标记不再需要（reface 正常收尾时也由本轮内部
        // 调用自然消费，不残留）。
        try {
          final prefs = await SharedPreferences.getInstance();
          if (prefs.getBool(_refacePendingKey) == true) {
            await prefs.remove(_refacePendingKey);
            db.db.execute('DELETE FROM ocr_meta');
            // #228：与 _reenrichCore 的清表点同口径，作废检索缓存。
            ref.invalidate(albumSearchControllerProvider);
            debugPrint('[album-pipeline] 检测到中断的 reface：补清 ocr_meta，整库重跑恢复人脸链');
          }
        } catch (e) {
          debugPrint('[album-pipeline] reface 标记消费失败（$e）');
        }

        // H1（2026-09-27）：待处理 = 无 visual_vec ∪ 无 ocr_meta 行（未删）。
        // enrich 对 FC 返回 'ocr:' partial 的图不落 ocr_meta 行（设计留待下轮
        // 重试）——若只判 visual_vec，这些图永久饿死：OCR 永缺 → 非 td →
        // 不判 carrier → 落视觉域（真机 28 张 CamScanner c0001 假簇根因）。
        todoBefore = _computeTodoIds(db);

        // 连败封顶门（algorithm-lens F1，2026-11-10）：此前这道门嵌在
        // `todoBefore.isEmpty` 分支内，而配额故障窗恰恰是「有照片待处理」的
        // 场景——门永远不可达，「连续 2 次失败后停止自动补跑」是空话，整轮
        // enrich（48 worker 上传 + 健康检查 + naming ×N×3 次 LLM）在故障窗
        // 内无限重烧。现提到 todo 空/非空两分支之前统一判。
        final cp = await _readCheckpoint();
        final interruptedStage = await _interruptedStage(cp);
        if (interruptedStage != null) {
          var failCount = cp!['failCount'] is int ? cp['failCount'] as int : 0;
          // P2（2026-11-15 diag-enrich）：todoBefore 非空=有新工作=新预算——
          // 连败计数当场落零放行（持久化，非仅本轮豁免）。恒败尾段（修复前
          // 的 dedup2 环）不得冻结新照片的自动 enrich；todo=0 的纯补跑轮
          // 仍受封顶门管辖（algorithm-lens F1 语义在空 todo 腿不变）。
          if (todoBefore.isNotEmpty && failCount > 0) {
            await _resetFailureCount();
            failCount = 0;
          }
          if (!force && failCount >= 2) {
            state = PipelineState(
              phase: PipelinePhase.error,
              stage: interruptedStage,
              error: '自动重试已暂停：上次连续失败 $failCount 次，请在设置中手动继续',
            );
            debugPrint('[album-pipeline] 自动重试已暂停：failCount=$failCount '
                'stage=$interruptedStage（手动继续清零）');
            return false;
          }
        }

        // 版本门只在真有照片时消耗（2026-11-08 首开死锁修复）：空库（含
        // 全新安装首帧）直接 noop，策略门不可达，v=0<2 不被消耗也不写 running。
        // 直接构造重置（绝非 copyWith：它会吞 error / 清不掉 startedAt），
        // 治愈一切非 running 残显、保证 noop 出口无横幅态。
        // Q0 B2r3：流式会话里批 worker 已把新图全部 enrich 完，扫后整轮
        // todo=0——但跨页重复对仍欠一次**全表** dedup1（批 worker 只按页粗筛，
        // 故意不碰 stage1）。流会话旗标只放行这一次 no-op 绕行，跑完在
        // dedup1 段消费清零；非流会话（普通增量/空扫）旗标缺失，照旧干净
        // no-op（Plan C T2 零工作语义不变）。
        streamDedupDue = todoBefore.isEmpty &&
            ref.read(ingestControllerProvider).streamEnrichPending == true;
        if (todoBefore.isEmpty && !streamDedupDue) {
          // T20 阶段断点：vec/ocr 全齐但上轮后段被杀（断点在位）→ 不 noop，
          // 落下去补跑后段（前段各控制器自算 todo，全齐即空转；后段幂等）。
          // 无断点才是真 noop；断点损坏/读失败按无断点处理。
          //
          // 补跑一次的真实调用面不是「一个失败请求 + 几秒本地活」：enrich
          // 健康检查、carrier 每个目录最多 3 次重试、naming ceil(N/5)×3 次
          // LLM 请求、VLM 兜底、evtidx 嵌入全都会重走，配额/计费按次发生。
          // 断点保留是配额恢复后自愈的前提；连败封顶门（见上方统一门）是
          // 唯一把这份代价封顶的机制。
          if (interruptedStage == null) {
            state = const PipelineState(phase: PipelinePhase.idle, stage: '');
            debugPrint('[album-pipeline] noop（无新增）');
            return false;
          }
          debugPrint('[album-pipeline] 上次中断在 $interruptedStage，本轮补跑后段');
        }

        // 本轮启动前已完成照片数（管线 todo 判据：vec/ocr/face 齐）= 活照片
        // 总数 − 本轮待处理数；0=首灌全量，漂移计数豁免仅此一轮生效。
        final doneBase = db.photoMeta.count() - todoBefore.length;
        firstIngest = doneBase == 0;
      } catch (e) {
        _stageExit(state.stage);
        _printStageSummary();
        _persistStageDurations();
        // 与 run 级 catch 同形：状态行 stage 保持动态值（'start' 非展示
        // stage、无中文标签，不写字面量避免 T5 slug 锁计数漂移），断点
        // 记 'start'——首个 _beginStage 之前的真实中断点，白名单内。
        state = PipelineState(
            phase: PipelinePhase.error,
            stage: state.stage,
            pending: state.pending,
            error: userFacingError(e));
        _recordFailure('start');
        debugPrint('[album-pipeline] 开工前检查失败: $e');
        return false;
      }

      // B3-T8 指纹缺席顺序门：与原有版本/阈值门合并为**一次**判定，老库
      // （v=0 + 空串）和已记录 v=2 但空串的老库都在 enrich/增量之前重聚，
      // 写实 embed_fp。空串旧行不会被跨模型纯门误挡（纯门跳过空串）。
      var fingerprintJustReclustered = false;
      var fingerprintAbsent = false;
      try {
        fingerprintAbsent =
            ReclusterPolicy.needsFingerprintBackfill(db.clusterDao.loadFingerprints());
      } catch (e) {
        debugPrint('[album-pipeline] 指纹缺席检查跳过（$e）');
      }

      // P2 增量漂移自动全量重聚（2026-10-25）：累计新增照片达阈值或算法版本变更时触发。
      // B3-T8 指纹缺席与版本门合并为同一状态机调用；本地档原本的「enrich 后
      // 再重聚」只适用于版本/阈值通道，缺席回填必须提前到 enrich/增量之前。
      // 计数在管线尾部按完成增量语义执行（2026-10-26 修：避免积压重复计数）。
      if (fingerprintAbsent || !activeLocal) {
        try {
          if (fingerprintAbsent || await ReclusterPolicy.shouldRecluster()) {
            state = PipelineState(
              phase: PipelinePhase.running,
              stage: 'recluster',
              pending: todoBefore.length,
              startedAt: DateTime.now().millisecondsSinceEpoch,
            );
            _stageEnter();
            try {
              debugPrint('[album-pipeline] 全量重聚类触发（版本/阈值/指纹缺席）');
              final ok = await ref.read(clusterControllerProvider.notifier).recluster(onFallback: recordClusterFallback);
              if (!ok) {
                _recordFailure('recluster');
              } else {
                await ReclusterPolicy.markReclusterDone();
              }
              fingerprintJustReclustered = true;
              _fingerprintReclusterDoneThisRun = true;
              _stageExit('recluster');
              debugPrint('[album-pipeline] 全量重聚类完成');
            } catch (e) {
              debugPrint('[album-pipeline] 全量重聚类失败（下轮重试）: $e');
              // 不清零计数，不让管线整体标红；#231：失败当刻入连败台账
              // （failCount+1、lastFailedAt），否则本轮若随后死在别的段，
              // 重聚失败零痕迹、封顶门数不到它。
              _recordFailure('recluster');
            }
          }
        } catch (e) {
          // SharedPreferences 不可用（测试环境）→ 跳过重聚检查
          debugPrint('[album-pipeline] 重聚策略检查跳过（$e）');
        }
      }

      state = PipelineState(
        phase: PipelinePhase.running,
        pending: todoBefore.length,
        startedAt: DateTime.now().millisecondsSinceEpoch,
      );
      debugPrint('[album-pipeline] start pending=${todoBefore.length}');
      _checkpoint('start');
      try {
        // 0) 自愈：thumb_path 悬空（文件丢失，如进程被杀于缩略图落盘后
        //    写库前/后的窗口）→ 重跑预处理再生缩略图。
        await _healBrokenThumbs();

        // 0.5) B9 stage1 事前合并：dHash≤8 像素级粗筛（省 embedding，
        //     0 API 成本）。须在 vectorize 前算好 skip 映射。
        //     Q0 B2：批级流式 enrich 不跑 stage1（批边界漏配）——全表粗筛
        //     在扫后整轮恰好一次；#159 环守卫仍由 replaceAll 承担。
        // 流会话旗标在这里无条件消费（dedup1 已跑=债已清，无论本轮 todo
        // 是空还是非空）：空 todo 轮靠它放行到此，非空轮本就跑到 dedup1。
        // 不清会在非空轮后残留一面"下一轮再跑一次"的假旗标，多烧一整轮。
        // 消费后第二次 runIfNeeded 回到干净 no-op。
        ref.read(ingestControllerProvider.notifier).consumeStreamEnrichPending();
        _beginStage('dedup1');
        // T6：compute isolate 内无跨 isolate stream，入口给总数、出口置满；
        // 段中只显示已用秒数，不谎报百分比。
        if (todoBefore.isNotEmpty) {
          state = state.copyWith(subDone: 0, subTotal: todoBefore.length);
        }
        final stage1Spy = debugStage1Spy;
        if (stage1Spy != null) {
          await stage1Spy(db);
        } else {
          await rebuildMergeStage1(db);
        }
        if (todoBefore.isNotEmpty) {
          _setStageSubProgress('dedup1', todoBefore.length, todoBefore.length);
        }

        // 1) OCR（enrich FC）+ 视觉泳道（MaaS 批量）+ tag（本地锚）。
        //    enrich(emb_vis=1 全量：OCR+视觉向量+tags，2026-09-23
        //    fc-tongyi 部署后恢复) → vectorize(MaaS，幂等兜底) → dedup2 →
        //    tags(本地锚) → cluster（2026-09-19 换模重排）；ocrvec 块级
//    文本嵌入已停（Plan C T1），全文补嵌无独立阶段；
        //    本地档走独立分支，只触发 enrichController 本地实现。
        // 尾段阶段隔离的失败台账（F4，2026-11-10）：单段失败仍让后续阶段
        // 跑完，但整轮必须落 error（否则相册页显示「照片整理完成」而视觉
        // 向量其实没生成）。
        //
        // 台账**必须提到两条处理路径分支之外**：此前它声明在 cloud 分支内，
        // 失败后 `return false` 直接退出 runIfNeeded，把与之完全无关的
        // modality/naming/events/evtidx 一并跳过——那几段不依赖 carrier
        // 与向量，故障窗内事件视图会静默冻结、命名永不发生，failCount
        // 到 2 后连自动续跑都停（B-3）。现改为「记失败 → 照跑独立尾段 →
        // 尾段跑完再判整轮 error」。
        final failedStages = <String>[];
        // 零工作出口（说谎镜 F1，2026-11-10）：enrich 有「一张没处理」的
        // 三种形态——门控未满足（gated）/档位绊线/本地模型缺失（skipReason
        // 非空）。它们返回空 failed，管线此前照常走完并弹「照片整理完成」，
        // 而新照片零向量零 OCR，且下轮重跑再弹一次。此变量记下暂停原因，
        // 由整轮裁决落 error（横幅可见、断点保留、设置页可续跑）。
        String? enrichSkipReason;
          if (activeLocal) {
            // 本地档：只触发 enrichController.start()（其内部走本地分支：visual_vec todo+charging/wifi 门）。
            // 云专属伴生（ocrController/vectorize/整批失败重扫/增量重建链）不跑——本地 OCR=B4 T4 未接线。
            debugPrint('[album-pipeline] enrich 本地档——触发 enrichController 本地分支');
            _beginStage('enrich');
            await ref.read(enrichControllerProvider.notifier).start();
            final es = ref.read(enrichControllerProvider);
            if (es.phase == EnrichPhase.gated) {
              enrichSkipReason = '已暂停：充电并连接 Wi-Fi 后自动继续';
            } else if (es.skipReason != null) {
              enrichSkipReason = '已跳过：${es.skipReason}';
            }

            // B5-3 本地尾段：enrich(OCR 行齐)→modality derive(td)→carrier→重聚。
            recomputeModalityAll(db);
            LocalCarrierService().classifyAll(db);
            try {
              if (!fingerprintJustReclustered &&
                  await ReclusterPolicy.shouldRecluster()) {
                final ok = await ref.read(clusterControllerProvider.notifier).recluster(onFallback: recordClusterFallback);
                if (!ok) {
                  _recordFailure('recluster');
                } else {
                  await ReclusterPolicy.markReclusterDone();
                }
              }
            } catch (e) {
              debugPrint('[album-pipeline] 本地重聚失败（下轮重试）: $e');
              // #231：与上方全量重聚同一口径，失败入连败台账。
              _recordFailure('recluster');
            }
          }
          // 2026-09-23 fc-tongyi 部署后：enrich FC 全量泳道（emb_vis=1，
          // OCR+视觉向量+tags 一次拿全，锚=tongyi_anchors_v2）；vectorize
          // 与本地锚为幂等兜底（enrich 落库后自动空转）。
          debugPrint('[album-pipeline] enrich cloud 模式启动（聚合 FC：OCR 泳道）');
          _beginStage('enrich');
          var wholeBatchFailed = false;
        // A2 (2026-10-23): 流式增量聚类+事件索引——enrich 每 300 张置一次
        // pending，enrich 返回后分块排水（§5.4/§8.4）。A 曲线
        // `.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`
        // 有 6 条 `A2 incremental rebuild done` 与 48 worker 抢全量向量
        // （enrich 期峰 1,043,478 KB）。B 曲线把 7 条标记合并成一把排水
        // 又把全部重建负载堆到 vectorize 之前（全跑峰 1,354,682 KB，
        // 劣于 A 的 1,120,836 KB）；因此有界排水按阶段分块、块间让出，
        // 与下游重阶段错开。48 常量/ramp 零改动（D1）。
        final rebuildDrain = RebuildDrain();

        // 重建三阶段拆到三次调用：每次只载入本阶段的对象图，不把
        // carrier/簇/事件索引三份全量向量图堆进同一次排水。任一阶段报错
        // 仍只吞本块，后续块照常排（与既有非致命语义一致）。
        final rebuildPhases = <Future<void> Function()>[
          () async {
            final db = await ref.read(appDatabaseProvider.future);
            // classifyAll 幂等（carrier==null 才判），可提前跑。
            await CarrierService(SoClient()).classifyAll(db);
          },
          _assignClustersIncremental, // 跳过已入簇照片
          () async {
            // T1：A2 中间态无管线内读者（全仓 grep：仅 debug 命令/UI/agent
            // 用户检索），真正权威重建在命名/事件重建之后的尾段做一次。
            // 这里只记 deferred，省掉会被尾段内容 hash 判定作废的中间嵌入。
            debugPrint('[album-pipeline] A2 evtidx 阶段 deferred 至尾段权威重建');
          },
        ];
        var rebuildRuns = 0;

        Future<void> incrementalRebuild() async {
          final phase = rebuildPhases[rebuildRuns++ % rebuildPhases.length];
          try {
            await phase();
            debugPrint('[album-pipeline] A2 增量重建分块完成');
          } catch (e) {
            debugPrint('[album-pipeline] A2 incremental rebuild error (non-fatal): $e');
          }
        }

        try {
          // enrich 期间只置 pending，不在 48 worker 上传窗口并发跑重建。
          final failed =
              await ref.read(enrichControllerProvider.notifier).start(
                onBatchDone: () {
                  rebuildDrain.mark();
                  debugPrint('[album-pipeline] A2 增量重建延至 enrich 返回后');
                },
              );
          final es = ref.read(enrichControllerProvider);
          if (es.phase == EnrichPhase.gated) {
            enrichSkipReason = '已暂停：充电并连接 Wi-Fi 后自动继续';
          } else if (es.skipReason != null) {
            enrichSkipReason = '已跳过：${es.skipReason}';
          }
          if (failed.isNotEmpty) {
            debugPrint('[album-pipeline] enrich 失败 ${failed.length} 张，本地 OCR 补跑');
            _beginStage('ocr');
            await ref.read(ocrControllerProvider.notifier).start();
          }
        } catch (e) {
          debugPrint('[album-pipeline] enrich 整批失败，本地 OCR 兜底: $e');
          wholeBatchFailed = true;
          _beginStage('ocr');
          await ref.read(ocrControllerProvider.notifier).start();
        } finally {
          // 成功/失败/异常三出口都排；无 pending 时零跑，pending 不留到下一轮。
          // 7 条标记分 4 块（2/2/2/1），每块仅一个重建阶段，避免一次性
          // 载入全量向量图紧贴 vectorize/cluster。
          while (rebuildDrain.pending) {
            await rebuildDrain.drain(incrementalRebuild);
            await Future<void>.delayed(Duration.zero);
          }
          // 排完统一刷一次 UI（classify_page 监听 libraryVersion）；
          // 每块都 bump 会让 7 条标记触发 7 次整页重算。
          if (rebuildRuns > 0) ref.read(libraryVersionProvider.notifier).bump();
        }
        // 尾段六阶段逐段隔离：单段失败仍让后续阶段跑完，但整轮必须落
        // error（否则相册页显示「照片整理完成」而视觉向量其实没生成）。
        // 台账在两条处理路径分支外声明（F4）。
        // 视觉泳道独立：OCR 成败均跑（断点续跑幂等；失败张下轮自动补）。
        _beginStage('vectorize');
        try {
          await ref.read(vectorizeControllerProvider.notifier).start();
        } catch (e) {
          debugPrint('[album-pipeline] vectorize 阶段失败（继续后续阶段，下轮补）: $e');
          failedStages.add('vectorize');
        }
        // dedup2 补跑（须在图折叠/全文补嵌前）。
        _beginStage('dedup2');
        try {
          await rebuildMergeStage2(db);
        } catch (e) {
          debugPrint('[album-pipeline] dedup2 阶段失败（继续后续阶段，下轮补）: $e');
          failedStages.add('dedup2');
        }
        // 本地锚分类写 main_tag（替换退役的 FC tags/main_tag）。
        _beginStage('tags');
        try {
          await _classifyTagsLocal(db);
        } catch (e) {
          debugPrint('[album-pipeline] tags 阶段失败（继续后续阶段，下轮补）: $e');
          failedStages.add('tags');
        }
        // 全文向量补嵌（D5/R9）：只补 FC 漏返的 ocr_full_vec，不写
        // text_block_vec3；内部吞错不重抛（R10），无独立 stage、不入
        // 失败台账（失败下轮自愈）。
        await _backfillOcrFullVecs();
        // carrier（2026-09-26 SO 载体分流，plan Task 4）：tags 后
        // cluster 前——td 图增量三域分流（hard > dir 缓存 > SO 文本）。
        // 幂等：carrier==null 才判；SO 挂 fail-open 下轮重试。
        _beginStage('carrier');
        try {
          await CarrierService(SoClient()).classifyAll(db);
        } catch (e) {
          debugPrint('[album-pipeline] carrier 阶段失败（继续后续阶段，下轮补）: $e');
          failedStages.add('carrier');
        }
        // cluster
        _beginStage('cluster');
        try {
          await _assignClustersIncremental();
        } catch (e) {
          debugPrint('[album-pipeline] cluster 阶段失败（继续后续阶段，下轮补）: $e');
          failedStages.add('cluster');
        }
        if (failedStages.isNotEmpty) {
          // F4：不再 return false——这里只是「本轮有缺口」的记录点，
          // 独立尾段（modality/naming/events/evtidx）照常跑，由尾部
          // 统一判 error。
          _recordFailure(failedStages.first);
          debugPrint('[album-pipeline] 部分阶段失败：${failedStages.join('、')}'
              '（继续跑独立尾段，本轮终态判 error）');
        }
        debugPrint('[album-pipeline] enrich cloud 完成（整批挂=$wholeBatchFailed）');


        // P2 recluster 计数：完成增量语义（2026-10-26 修）。照片离开 todo
        //（获得 vec/ocr/face）才计数，积压不重复。首灌全量（firstIngest）
        // 排干 todo 时豁免——一次推过 200 阈值会让下轮空 todo 再触发全量
        // 重聚（2026-11-08 首开复发根因）；普通增量收尾照常计数。
        // 放在两条处理路径汇合点（modality 前），确保所有路径测量一次。
        try {
          final dbAfter = await ref.read(appDatabaseProvider.future);
          final todoAfter = _computeTodoIds(dbAfter);
          final delta = reclusterDriftDelta(
            todoBefore: todoBefore.length,
            todoAfter: todoAfter.length,
            firstIngest: firstIngest,
          );
          if (delta > 0) {
            await ReclusterPolicy.increment(delta);
            debugPrint('[album-pipeline] recluster 计数: +$delta 张（积压 ${todoAfter.length}）');
          }
        } catch (e) {
          debugPrint('[album-pipeline] recluster 计数失败（非致命）: $e');
        }

        // 4.5) modality 阶段保留为阶段标签，但不再重复 derive（T5）。
        // 证明：本地与云端两条路径均在进入此处前已 derive——本地分支在
        // carrier 前置（:1153）；cloud/DAG 分支的 _classifyTagsLocal
        // 内 (:1907) 在最后一次 OCR 写入之后重算；此后 carrier/cluster
        // 只写 carrier/photo_cluster，不写 derive 输入（ocr_meta /
        // dirName / fileName / timeSource）。本行曾是全量 UPDATE 事务
        // 重复跑，删掉不改变任何 derive 结果。
        _beginStage('modality');

        // 4.7) 簇链移植一期：四级命名服务（L1-L3 LLM + L4 VLM 清单）。
        // 模式出口门（#216/N2，2026-11-13）：本地档不跑云命名与云事件
        // 索引——命名 L1-L3 走云端 LLM、L4 上传缩略图+OCR，evtidx 走云
        // 嵌入，全是出站请求；进程内切到本地档的当轮（「重启后生效」绊线
        // 已拒绝 enrich）也不得借共享尾段出站。events/modality 为纯本地
        // 计算，照常跑。
        _beginStage('naming');
        if (!activeLocal) {
          await _runNamingService();
        } else {
          debugPrint('[album-pipeline] 本地档跳过云命名（L1-L3/VLM）');
        }

        // 5) 事件重建（全量重算，1.5s 量级；纯本地，无出站）。
        _beginStage('events');
        await ref.read(eventControllerProvider.notifier).rebuild();
        if (ref.read(eventControllerProvider).error != null) {
          failedStages.add('events');
          // 尾部 failedStages 分支只断点+终态，不写 recent-errors，故就地落一条。
          unawaited(_appendRecentError('events', reason: kEventRebuildFailure));
        }

        // 6) 事件索引（内容 hash 失效才重建；云嵌入=出站，本地档跳过）。
        _beginStage('evtidx');
        if (!activeLocal) {
          _evtidxProgress = (done, total) =>
              _setStageSubProgress('evtidx', done, total);
          await _rebuildEventIndexOnce(finalChance: false);
          _evtidxProgress = null;
        } else {
          debugPrint('[album-pipeline] 本地档跳过云事件索引（Tongyi 嵌入）');
        }
        // 尾段已决（含本地档跳过）：早退兜底不再补建。
        _evtidxTailDoneThisRun = true;

        // P2-T4：退出最后阶段 + 打印/持久化本轮耗时摘要。
        _stageExit('evtidx');
        _printStageSummary();
        _persistStageDurations();

        // 事件/旅行已重建：bump 库版本，驱动时间轴等 watch 方 provider 重算。
        ref.read(libraryVersionProvider.notifier).bump();
        // F4 整轮裁决：独立尾段已全部跑完，此时才判终态。有缺口就落
        // error（阶段=首个失败段，断点保留供下轮补跑），绝不报「完成」。
        // 零工作终态（说谎镜 F1）：enrich 一张没做（门控/绊线/缺模型），
        // 本轮没有任何真实进展——绝不报「照片整理完成」。落 error 保留
        // 断点，横幅给出可执行的中文原因，下轮条件满足时自动续跑。
        if (failedStages.isEmpty && enrichSkipReason != null) {
          _stageExit(state.stage);
          _printStageSummary();
          _persistStageDurations();
          state = PipelineState(
              phase: PipelinePhase.error,
              stage: 'enrich',
              pending: state.pending,
              error: enrichSkipReason);
          _checkpoint('enrich'); // 保留断点供下轮续跑，不计连败（门控非失败）
          debugPrint('[album-pipeline] 本轮 $enrichSkipReason');
          return false;
        }
        if (failedStages.isNotEmpty) {
          _stageExit(state.stage);
          _printStageSummary();
          _persistStageDurations();
          final msg = '本轮部分阶段失败：${failedStages.join('、')}'
              '${enrichSkipReason == null ? '' : '（另：$enrichSkipReason）'}'
              '（下轮或手动重试将补跑）';
          state = PipelineState(
              phase: PipelinePhase.error,
              stage: failedStages.first,
              pending: state.pending,
              error: msg);
          // 断点的 stage 已被尾段推进覆写成 'evtidx' 等——补写回首个失败段，
          // 让「出错在哪一步」在设置页与下一轮续跑判断里都指向真实缺口。
          // 不带 failCountIncrement：连败计数已在失败当刻计过，此处只改 stage。
          _checkpoint(failedStages.first);
          debugPrint('[album-pipeline] $msg');
          return false;
        }
        // T20：跑到 done 才清断点（error 保留——下轮空 todo 据此补跑后段）。
        // #226：清除失败（remove=false/抛异常）不再无条件报 done——断点仍在
        // 位会让下轮空 todo 补跑全尾段，用户须看到中文原因才知道异常在续。
        if (!await _clearCheckpoint()) {
          state = PipelineState(
              phase: PipelinePhase.error,
              stage: state.stage,
              pending: state.pending,
              error: '断点清除失败，下轮可能补跑尾段');
          debugPrint('[album-pipeline] 断点清除失败，本轮不标 done');
          return false;
        }
        state = state.copyWith(phase: PipelinePhase.done, stage: '');
        debugPrint('[album-pipeline] done');
        return true;
      } on _PipelineSuspend {
        // CRACK-suspend：边界挂起收尾。断点已在 [_beginStage] 落盘（保留
        // 已完成阶段名 + pausedAt），终态 idle 非红底错误；watchdog 在
        // finally 里照常停。回前台的 runIfNeeded（album_page resumed 通道）
        // 从断点续跑——todo 非空全链重跑、空 todo 按 _interruptedStage 补
        // 后段，两路都被既有机制覆盖，本分支不额外安排续跑逻辑。
        _printStageSummary();
        _persistStageDurations();
        debugPrint('[album-pipeline] 后台挂起：断点保留待回前台续跑');
        return false;
      } catch (e) {
        _stageExit(state.stage);
        _printStageSummary();
        _persistStageDurations();
        state = PipelineState(
            phase: PipelinePhase.error,
            stage: state.stage,
            pending: state.pending,
            error: userFacingError(e));
        // #232：stage 还空着（首个 _beginStage 之前，如 _healBrokenThumbs
        // 挂掉）时落 'start' 而非 ''——空串会被 _interruptedStage 的白名单
        // 拒收，连败封顶门永远不可达、自愈链断掉。'start' 是白名单内的
        // 真实中断点（见 isKnownCheckpointStage 注释）。
        _recordFailure(state.stage.isEmpty ? 'start' : state.stage);
        debugPrint('[album-pipeline] error $e');
        return false;
      }
    } finally {
      // watchdog 与 _inFlight 同生命周期：runIfNeeded 的唯一外层 finally
      // 覆盖全部出口（成功 return true / error return false / 早退 return
      // false），绝不泄漏 Timer.periodic。
      //
      // A-m5：退出前等断点链落盘。`_recordFailure` / `_checkpoint` 都是
      // 入队即返回，不等就可能在调用方读到 pref 之后才写进去——既让
      // 「本轮已结束」的观察失真，也会把调用方随后写的状态覆盖掉。
      await _flushCheckpoints();
      // T1：早退兜底（挂起/异常/取消/开工前失败）补一次事件索引。真
      // rebuild 自带内容 hash 门，未变化零嵌入；本地档禁止出站。
      if (!_evtidxTailDoneThisRun && _evtidxCloudAllowedThisRun) {
        try {
          await _rebuildEventIndexOnce(finalChance: true);
        } catch (e) {
          debugPrint('[album-pipeline] evtidx 早退兜底失败（下轮 hash 门重试）: $e');
        }
      }
      _watchdogStop();
      _inFlight = false;
      // T4：管线结束（成功/错误/挂起），停止前台服务。
      unawaited(DataSyncService.stop());
    }
  }

  /// T6：段内计数更新（只在 running 且 stage 匹配时落，防并行泳道互噬）。
  void _setStageSubProgress(String stage, int done, int total) {
    if (state.phase != PipelinePhase.running || state.stage != stage) return;
    state = state.copyWith(subDone: done, subTotal: total);
  }

  /// T1：尾段权威重建（A2 中间态无管线内读者，见 plan.md T1）。
  /// [finalChance] = run 级 finally 早退兜底：只在尾段未跑时调用；
  /// 真重建自带内容 hash 门（未变则零嵌入），重复调用无害。
  Future<void> _rebuildEventIndexOnce({required bool finalChance}) async {
    final spy = debugEvtidxRebuild;
    if (spy != null) {
      await spy();
    } else {
      final db = await ref.read(appDatabaseProvider.future);
      await EventIndexService(db, TongyiEmbeddingClient())
          .rebuild(onProgress: _evtidxProgress);
    }
    debugPrint('[album-pipeline] evtidx rebuild（${finalChance ? '早退兜底' : '尾段权威'}）');
  }

  Future<void> _healBrokenThumbs() async {
    final db = await ref.read(appDatabaseProvider.future);
    final broken = <String>[];
    for (final m in db.photoMeta.listAll()) {
      final tp = m.thumbPath;
      if (tp == null || !File(tp).existsSync()) broken.add(m.id);
    }
    if (broken.isEmpty) return;
    debugPrint('[album-pipeline] heal thumbs: ${broken.length} 张');
    final thumbs = await ref.read(thumbsDirProvider.future);
    final pre = Preprocessor(
        dao: db.photoMeta,
        thumbsDir: thumbs,
        videoExtractor: VideoKeyframeExtractor(cacheDir: thumbs));
    for (final id in broken) {
      try {
        final asset = await AssetEntity.fromId(id);
        if (asset == null) continue;
        final m = asset.type == AssetType.video
            ? await pre.processVideo(asset)
            : await pre.process(asset);
        if (m == null) continue;
        db.photoMeta.upsert(m);
      } catch (e) {
        debugPrint('[album-pipeline] heal fail $id: $e');
      }
    }
  }

  /// 三域增量指派（2026-09-27 SO 载体分流 Task 6）：新照片（无
  /// photo_cluster 行）按 carrier 入对应域——取该域现有簇质心，
  /// cos≥域 mergeCos 并入（质心滑动），否则新簇（域前缀续号）。
  /// FC 指纹检查随云端聚类退役一并移除（端侧聚类无指纹概念）；
  /// 无既有簇时退化为全量三域重聚（recluster）。
  Future<void> _assignClustersIncremental() async {
    final db = await ref.read(appDatabaseProvider.future);
    final clustered = {
      for (final r in db.db.select('SELECT photo_id FROM photo_cluster'))
        r['photo_id'] as String,
    };
    final fullVecs = db.ocrFullVec.loadAll();
    final visVecs = db.visualVec.loadAll();
    // 一次 listAll 供 carrierOf/timeOfId 两映射共用（两读之间全同步零 await）。
    final metas = db.photoMeta.listAll();
    final liveMetaIds = {for (final m in metas) m.id};
    final carrierOf = {for (final m in metas) m.id: m.carrier};

    // 域路由（与 recluster 同口径）：doc 且有全文向量入 DOC；screen 且有
    // 视觉向量入 SCREEN；doc 无文本向量者留白不入视觉域（字图混入视觉
    // 聚类是本架构要消灭的错分），enrich 补齐向量后下轮归位。
    final todoDoc = <String>[];
    final todoScreen = <String>[];
    final todoVisual = <String>[];
    var docNoVec = 0, screenNoVec = 0; // P1-10：载体已判但向量缺位计数
    for (final pid in {...fullVecs.keys, ...visVecs.keys}) {
      if (clustered.contains(pid)) continue;
      // 软删照片与孤儿向量（无活 photo_meta 行）不进 todo，也不虚增诊断计数。
      if (!liveMetaIds.contains(pid)) continue;
      final carrier = carrierOf[pid];
      if (carrier == 'doc') {
        if (fullVecs.containsKey(pid)) {
          todoDoc.add(pid);
        } else {
          docNoVec++; // P1-10：doc 载体无全文向量
        }
      } else if (carrier == 'screen') {
        if (visVecs.containsKey(pid)) {
          todoScreen.add(pid);
        } else {
          screenNoVec++; // P1-10：screen 载体无视觉向量
        }
      } else if (visVecs.containsKey(pid)) {
        todoVisual.add(pid);
      }
    }
    if (docNoVec > 0 || screenNoVec > 0) {
      final line = '[album-pipeline] 载体已判但向量缺位：'
          'doc=$docNoVec 张（待enrich补全文）、screen=$screenNoVec 张（待enrich补视觉）';
      debugPrint(line);
      debugDiagnoseLineSink?.call(line);
    }
    if (todoDoc.isEmpty && todoScreen.isEmpty && todoVisual.isEmpty) return;

    // c 实拍域增量按拍摄时间升序（S1b 会话覆盖正确性）：老照片先落地，
    // 同会话内后到的照片才能被会话门拉进已有组。无时间照片排尾（不参与
    // 会话门，新簇序与既有行为等价）。
    final timeOfId = {for (final m in metas) m.id: m.exifTime?.millisecondsSinceEpoch};
    todoVisual.sort((a, b) {
      final ta = timeOfId[a], tb = timeOfId[b];
      if (ta == null && tb == null) return 0;
      if (ta == null) return 1;
      if (tb == null) return -1;
      return ta.compareTo(tb);
    });

    final cents = db.clusterDao.loadCentroids();
    // 无既有簇（首跑/换代）：全量三域重聚，纯门无簇可判（空 map allow）。
    if (cents.isEmpty) {
      if (!_fingerprintReclusterDoneThisRun) {
        final ok = await ref.read(clusterControllerProvider.notifier).recluster(onFallback: recordClusterFallback);
        if (!ok) _recordFailure('recluster');
      }
      return;
    }
    // B3-T8：本轮向量维度只从**已载入**的质心/向量实际长度推断，禁止写死；
    // d 走文本模型常量，s/c 走视觉模型常量（与全量写点同一真值源）。
    final expectedFp = <String, String>{};
    for (final prefix in const ['d', 's', 'c']) {
      final dim = switch (prefix) {
        'd' => fullVecs.values.isNotEmpty ? fullVecs.values.first.length : 0,
        _ => visVecs.values.isNotEmpty ? visVecs.values.first.length : 0,
      };
      if (dim == 0) continue;
      expectedFp[prefix] = prefix == 'd'
          ? '${AppConfig.textEmbModel}|d|$dim'
          : '${AppConfig.embeddingModel}|$prefix|$dim';
    }
    final loadedFps = db.clusterDao.loadFingerprints();
    final gate = resolveFingerprintGate(loadedFps, expectedFp);
    if (!gate.allow) {
      final sameDim = loadedFps.entries.any((e) {
        if (e.value.isEmpty) return false;
        final parts = e.value.split('|');
        return parts.length == 3 && int.tryParse(parts[2]) != null &&
            expectedFp.values.any((fp) => fp.split('|').last == parts.last &&
                fp.split('|').first != parts.first);
      });
      debugPrint('[album-cluster] 嵌入指纹不匹配，跳过增量改全量重聚');
      if (sameDim) {
        debugPrint('[album-cluster] 警告：同维指纹不匹配，向量行可能早于当前指纹纪元，'
            '残差混用风险见台账 B3-CROSSLINE-SAME-DIM');
      }
      final ok = await ref.read(clusterControllerProvider.notifier).recluster(onFallback: recordClusterFallback);
      if (!ok) _recordFailure('recluster');
      return;
    }
    final existingMembers = db.clusterDao.loadMembership();

    // 单域增量：域质心子集 + assignIncremental（质心滑动/新簇判定都在
    // 纯函数内）→ applyIncremental 落库。返回 (并入簇数, 新建簇数)。
    // [timeOfId] 非空时启用会话内二次机会（S1b，仅 c 域传入）：照片会话
    // id + 既有簇会话集（由成员照片时间现算的会话 id 现构建，无持久化列）。
    (int, int) assignDomain(String prefix, double mergeCos,
        List<String> todo, Map<String, Float32List> vecs,
        {Map<String, int?>? timeOfId}) {
      final domCents = [
        for (final c in cents)
          if (c.$1.startsWith(prefix)) c,
      ];
      List<int?>? photoSess;
      List<Set<int>>? centSess;
      if (timeOfId != null) {
        // 会话 id 须全局一致：整个 c 池（既有 c 成员 ∪ todo）一条时间链
        // 编号，照片和既有簇都查同一映射。链只在 c 池内连（s/d 照片不
        // 参与，与离线验证口径一致）。
        final pool = <String>[
          for (final me in existingMembers.entries)
            if (me.value.startsWith('c')) me.key,
          ...todo,
        ];
        final poolSess = buildSessionIds(
            ids: pool,
            timesMs: timeOfId,
            gapMin: ClusterController.visualSessionGapMin);
        final sessOf = {for (var i = 0; i < pool.length; i++) pool[i]: poolSess[i]};
        photoSess = [for (final pid in todo) sessOf[pid]];
        centSess = [
          for (final c in domCents)
            {
              for (final me in existingMembers.entries)
                if (me.value == c.$1 && sessOf[me.key] != null) sessOf[me.key]!,
            },
        ];
      }
      final res = assignIncremental(
        photoIds: todo,
        vectors: [for (final pid in todo) vecs[pid]!],
        centroids: [for (final c in domCents) c.$2],
        centroidSizes: [for (final c in domCents) c.$3],
        threshold: mergeCos,
        photoSessionIds: photoSess,
        centroidSessionIds: centSess,
        sessionThreshold:
            photoSess != null ? ClusterController.visualSessionCos : null,
      );

      // 求和-均值质心：逐成员逐 k 累加 v[k]/n（结合序与原内联循环逐字节
      // 同）。仅服务下方两处真求和-均值循环（prune 临时簇质心 + 新簇质心）；
      // 滑动合并循环（旧质心加权递推，见 updates 分支）语义不同不在此面。
      Float32List meanOf(List<Float32List> vs) {
        final out = Float32List(vs.first.length);
        for (final v in vs) {
          for (var k = 0; k < out.length; k++) {
            out[k] += v[k] / vs.length;
          }
        }
        return out;
      }

      // T2: NN-cos 质检门（增量路径）——在 applyIncremental 前插入 prune
      // 批量规模保护：>100 张跳过（计划风险表缓解，O(size²) 累积）
      if (todo.length <= 100) {
        // 分域 gate 常量（与全量路径一致）
        final gate = prefix == 'd'
            ? ClusterController.docNnCosGateLocal
            : ClusterController.visualNnCosGateLocal;
        final minSize = ClusterController.nnCosMinSizeLocalVisual;

        // 从 AssignResult 构建 DomainCluster 列表
        final byIdx = <int, List<AssignResult>>{};
        for (final r in res) {
          byIdx.putIfAbsent(r.clusterIdx, () => []).add(r);
        }

        final clusters = <DomainCluster>[];
        for (final e in byIdx.entries) {
          final members = e.value;
          final centroid = meanOf([for (final m in members) vecs[m.photoId]!]);
          // 临时 clusterId（合并簇用负索引，新簇用正索引）
          final tempCid = members.first.createdNew
              ? 'new_${e.key}'
              : 'merge_${e.key}';
          clusters.add(DomainCluster(
            clusterId: tempCid,
            members: [for (final m in members) m.photoId],
            centroid: centroid,
            repPhotoId: members.first.photoId, // 临时值，后续重选
          ));
        }

        // 调用 prune
        final pruned = pruneDriftedDomainClusters(
          ids: todo,
          vectors: [for (final pid in todo) vecs[pid]!],
          clusters: clusters,
          gate: gate,
          minSize: minSize,
        );

        // 从 pruned 结果重建 res（若 prune 有拆分）
        if (pruned.length != clusters.length) {
          // photoId → 原指派结果（assignIncremental 每 photoId 恰一条），
          // 一次建表替代逐 pid 的 O(n²) where-scan。
          final byPhoto = {
            for (final e in byIdx.entries)
              for (final m in e.value) m.photoId: m,
          };
          // 重建 AssignResult 列表
          res.clear();
          // #235：单例各给唯一负索引。共享 -1 会让下方 byIdx 分组把多个
          // 单例并成一组、落库成一个混合新簇（不同源簇拆出的照片被永久
          // 归并）。createdNew 分支只用 clusterIdx 作分组键、不回查
          // domCents，负值恒安全。
          var singletonIdx = -1;
          for (final c in pruned) {
            for (final pid in c.members) {
              final original = byPhoto[pid]!;

              // 判断是保留原簇还是拆成新单张簇
              final isSingleton = c.members.length == 1;
              if (isSingleton && !original.createdNew) {
                // 原本并入旧簇，现被拆出为单张 → 标为新簇
                res.add(AssignResult(
                  photoId: pid,
                  clusterIdx: singletonIdx--,
                  dist: original.dist,
                  createdNew: true,
                ));
              } else {
                res.add(original);
              }
            }
          }
        }
      }
      // 新簇起始号 = 该前缀既有簇最大数字后缀 + 1（防删簇后撞号）。
      var next = 0;
      for (final c in domCents) {
        final n = int.tryParse(c.$1.substring(prefix.length)) ?? 0;
        if (n > next) next = n;
      }
      final byIdx = <int, List<AssignResult>>{};
      for (final r in res) {
        byIdx.putIfAbsent(r.clusterIdx, () => []).add(r);
      }
      final updates = <(String, Float32List, int, List<(String, double)>)>[];
      final creates = <(String, Float32List, List<(String, double)>)>[];
      final repUpdates = <String, String>{};
      for (final e in byIdx.entries) {
        final members = e.value;
        if (!members.first.createdNew) {
          final (cid, oldCent, oldSize) = domCents[e.key];
          // 滑动合并：new = old*(n-1)/n + v/n（与 assignIncremental 内部
          // 同式，此处重算落库用质心）。
          final merged = Float32List.fromList(oldCent);
          var size = oldSize;
          final distAcc = <(String, double)>[];
          for (final m in members) {
            final v = vecs[m.photoId]!;
            size += 1;
            for (var k = 0; k < merged.length; k++) {
              merged[k] = merged[k] * ((size - 1) / size) + v[k] * (1.0 / size);
            }
            distAcc.add((m.photoId, m.dist));
          }
          updates.add((cid, merged, size, distAcc));
          // rep 维护：按新质心重选（超 tieBand 才换人，带内保持现任）。
          // 向量缺席的旧成员（换前代数据）跳过，主判据仍有效。
          final allIds = [
            for (final me in existingMembers.entries)
              if (me.value == cid && vecs.containsKey(me.key)) me.key,
            ...distAcc.map((m) => m.$1),
          ];
          final rep = pickRepIncremental(
            memberIds: allIds,
            vectors: [for (final p in allIds) vecs[p]!],
            centroid: merged,
            currentRep: db.clusterDao.repOf(cid),
          );
          if (rep != null) repUpdates[cid] = rep;
        } else {
          next++;
          final cid = '$prefix${next.toString().padLeft(4, '0')}';
          final cent = meanOf([for (final m in members) vecs[m.photoId]!]);
          creates.add((cid, cent, [
            for (final m in members) (m.photoId, m.dist),
          ]));
        }
      }
      // R3-F4：本轮现铸的 `$prefixNNNN` 不在 loadedFps 中；按 cid 首字符
      // 域前缀回退本域期望指纹，保证新行 100% 非空、下一轮不重复回填。
      final embedFps = <String, String>{
        for (final c in creates)
          c.$1: loadedFps[c.$1]?.isNotEmpty == true
              ? loadedFps[c.$1]!
              : (expectedFp[c.$1[0]] ?? ''),
      };
      db.clusterDao.applyIncremental(updates, creates,
          repUpdates: repUpdates, embedFps: embedFps);
      return (updates.length, creates.length);
    }

    final d =
        assignDomain('d', ClusterController.docMergeCos, todoDoc, fullVecs);
    final s = assignDomain(
        's', ClusterController.visualMergeCos, todoScreen, visVecs);
    final v = assignDomain(
        'c', ClusterController.visualMergeCos, todoVisual, visVecs,
        timeOfId: timeOfId);
    debugPrint('[album-pipeline] cluster 三域增量: '
        'doc 并${d.$1}建${d.$2} / screen 并${s.$1}建${s.$2} / '
        'visual 并${v.$1}建${v.$2}'
        '（新照片 ${todoDoc.length + todoScreen.length + todoVisual.length} 张）');
  }

  /// 全文向量补嵌（D5）：只补 FC 漏返的 ocr_full_vec，不写 text_block_vec3。
  /// 经 provider 调用（R9）：保住测试 override 拦截链；start(backfillOnly)
  /// 分支内部吞错不重抛（R10），失败下轮自愈，绝不把 error 态带进管线。
  Future<void> _backfillOcrFullVecs() async {
    final oc = ref.read(ocrVecControllerProvider.notifier);
    oc.setApiKey(AppConfig.defaultTextEmbKey);
    await oc.start(backfillOnly: true);
  }

  /// 处理「有向量但无 tag」的缺者（enrich anchor 失败/整批挂）。
  Future<void> _classifyTagsLocal(AppDatabase db) async {
    // derive 先行（2026-09-24 修复）：recompute 纯事实、不依赖锚资产与
    // 分类结果——此前在函数尾部被 todo.isEmpty 早退连带跳过（enrich
    // 先写满 photo_tag 时），text_dominant 保持默认 false → ocrvec 全跳、
    // 文本向量通道零填充（真机日志闭环实证）。
    // 架构契约 v18（2026-09-23）：modality 三字段由 recomputeModalityAll
    // 纯事实全量 derive（幂等；锚位阶语义由大类终审承接）；
    // stage 'modality' 段的再次 derive 天然零改判。
    final corrected = recomputeModalityAll(db);
    final clf = await AnchorTagClassifier.load();
    if (clf == null) {
      debugPrint('[album-pipeline] tags: 锚资产缺失，跳过'
          '（modality derive 改判 $corrected 张）');
      return;
    }
    final tagged = db.photoTag.donePhotoIds();
    final corpus = db.visualVec.loadAll();
    final todo = {
      for (final e in corpus.entries)
        if (!tagged.contains(e.key)) e.key: e.value,
    };
    if (todo.isEmpty) {
      debugPrint('[album-pipeline] tags 本地锚分类 0 张'
          '（modality derive 改判 $corrected 张）');
      return;
    }
    final res = await compute(classifyAnchorsIsolate, (clf.anchors, todo));
    for (final e in res.entries) {
      db.photoTag.upsert(PhotoTagRow(
        photoId: e.key,
        mainTag: e.value,
        subTags: const [],
        scores: const [],
        rawTags: const [],
        quality: 0.0, // 本地锚无 raw tag/质量分（L3 判据退化，已接受）
      ));
    }
    debugPrint('[album-pipeline] tags 本地锚分类 ${res.length} 张'
        '（modality derive 改判 $corrected 张）');
  }

  /// 簇链命名（2026-09-29 默认化）：只筛未名簇进 L1-L3（幂等——已命名簇
  /// 不再重复调用 LLM，VLM/用户精修名不被覆盖）；L1-L3 后剩余未名 ≥2 张
  /// 簇由 VLM 看图命名兜底（默认自动，MaaS qwen3.7-flash）。
  Future<void> _runNamingService() async {
    final db = await ref.read(appDatabaseProvider.future);
    final liveMetaIds = {for (final m in db.photoMeta.listAll()) m.id};
    final tags = {
      for (final t in db.photoTag.listAll())
        if (liveMetaIds.contains(t.photoId)) t.photoId: t,
    };
    final ocr = {
      for (final o in db.ocrMeta.listAll())
        if (liveMetaIds.contains(o.photoId)) o.photoId: o,
    };
    final clusters = <String, List<String>>{};
    for (final r in db.clusterDao.liveClusterMembers()) {
      clusters.putIfAbsent(r.clusterId, () => []).add(r.photoId);
    }
    final namedIds = {
      for (final c in db.clusterDao.listAll())
        if (c.name != null && c.name!.isNotEmpty) c.clusterId,
    };
    final todo = unnamedOnly(clusters, namedIds);
    if (todo.isEmpty) {
      debugPrint('[album-pipeline] naming: 全部已命名，跳过');
      return;
    }
    final svc = NamingService(tags: tags, ocr: ocr, clusters: todo);
    final result = await svc.nameAll();
    var named = 0;
    for (final entry in result.names.entries) {
      db.clusterDao.setName(entry.key, entry.value, nameSrc: 'auto');
      named++;
    }
    debugPrint('[album-pipeline] naming: L1-L3 命名 $named 簇（输入 ${todo.length}）');
    // L4 兜底：VLM 看图命名（默认化——只跑仍未名的 ≥2 张簇）。
    final (vlmDone, vlmFailed) = await ref
        .read(eventVlmControllerProvider.notifier)
        .nameUnnamedClusters();
    debugPrint('[album-pipeline] naming: VLM 兜底命名 $vlmDone 簇'
        '（失败 $vlmFailed）');
  }
}

final pipelineControllerProvider =
    NotifierProvider<PipelineController, PipelineState>(PipelineController.new);

/// 当前 stage 的 (done, total)（P4）。非计数型 stage（dedup1/dedup2/
/// carrier/cluster/tags）或管线未运行时返回 null。
final pipelineStageProgressProvider = Provider<(int, int)?>((ref) {
  final p = ref.watch(pipelineControllerProvider);
  if (p.phase != PipelinePhase.running) return null;
  switch (p.stage) {
    case 'enrich':
      final s = ref.watch(enrichControllerProvider);
      if (s.totalAll <= 0) return (s.done, s.total);
      // 固定分母+跨重启累计（D2/R1）：运行中 done=本轮新增完成数，加
      // doneBase 才是库内累计；终态 T3a 已把 done 校准为库内绝对完成数，
      // 不能再加基数（断点续跑+partial 会双计虚报 100%，见
      // .internal-notes/sdd/2026-11-08-first-open-fix-a/task-T3a-rereview.md
      // §Cross-task handover 裁决 (a)）。
      final doneAll =
          s.phase == EnrichPhase.done ? s.done : s.doneBase + s.done;
      return (doneAll.clamp(0, s.totalAll), s.totalAll);
    case 'ocr':
      final s = ref.watch(ocrControllerProvider);
      return (s.done, s.total);
    case 'vectorize':
      final s = ref.watch(vectorizeControllerProvider);
      return (s.done, s.total);
    default:
      return null;
  }
});

/// T6 段内进度派生（独立 provider，旧 pipelineStageProgressProvider 签名
/// `(int,int)?` 不变，防止连带改一堆既有测试）。无计数段只给已用秒数。
class StageSubProgress {
  const StageSubProgress({
    required this.label,
    this.done,
    this.total,
    required this.elapsedSec,
  });

  final String label;
  final int? done;
  final int? total;
  final int elapsedSec;

  /// 中文一行：有计数=「本段：X/Y · 已用 Ns」，否则「本段：已用 Ns」。
  @override
  String toString() => done == null || total == null || total == 0
      ? '本段：已用 ${elapsedSec}s'
      : '本段：$done/$total · 已用 ${elapsedSec}s';
}

final pipelineStageSubProgressProvider = Provider<StageSubProgress?>((ref) {
  final p = ref.watch(pipelineControllerProvider);
  if (p.phase != PipelinePhase.running || p.stage.isEmpty) return null;
  return StageSubProgress(
    label: pipelineStageLabel(p.stage) ?? '整理',
    done: p.subDone,
    total: p.subTotal,
    elapsedSec: p.stageElapsedSec,
  );
});
