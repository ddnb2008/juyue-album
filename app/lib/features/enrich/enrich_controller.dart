/// 聚合 enrich 控制器（2026-09-12）。
///
/// 编排 enrich 服务：enrich = OCR + 视觉泳道 + tags（2026-09-23 恢复
/// emb_vis=1 且 FC 恢复 tags/main_tag 真值），一次上传中图拿
/// OCR+ocr_vec+visual_vec+photo_tag（tags 阶段保留幂等兜底）。
/// - 断点续跑：主判据 ocr 行缺位，视觉缺位由 vectorize 兜底幂等补
///   （ocr_full_vec 刻意不在判据内——加分资产非产线依赖，缺位曾致
///   每轮管线永久重跑，见 computeEnrichTodo）
/// - dedup skip 成员不调 API（同 legacy 口径）
/// - 8 并发 worker-pool
/// - 失败收集：返回失败 id 列表供 pipeline 决定 legacy 补跑
/// - 连续 5 张连接失败 → 整批切 legacy（服务器挂）
library;

import 'dart:async';
import 'dart:collection' show Queue;
import 'package:flutter/services.dart';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../core/db/ocr_meta_dao.dart';
import '../../core/db/photo_tag_dao.dart';
import '../../data/enrich/enrich_client.dart';
import '../../data/enrich/enrich_isolate.dart';
import '../../data/face/local_face_client.dart';
import '../../data/face/face_ort_client.dart' show FaceOrtClient;
import '../../data/face/photo_face_convert.dart';
import '../../core/db/face_dao.dart';
import '../../domain/photo_meta.dart';
import '../pipeline/face_service.dart';
import '../scan/ingest_controller.dart';
import '../local_mode/local_enrich_runner.dart'
    show LocalEnrichRunner, kLocalEnrichConcurrency, ThermalMonitor;
import '../local_mode/active_mode.dart' show ActiveMode, ActiveModePrefs;
import '../local_mode/local_model_paths.dart'
    show localModelPaths, eggTokenizerPath, loadEggTokenizer;
import '../local_mode/egg_vision_embed.dart' show EggVisionEmbed;
import '../local_mode/egg_text_embed.dart' show EggTextEmbed;
import '../local_mode/ort_client.dart' show OrtClient;
import '../local_mode/tokenizer/hf_tokenizer.dart' show HfTokenizer;
import '../../data/ocr/paddle_ocr_native_service.dart'
    show PaddleOcrNativeService;
import '../../core/db/ocr_full_vec_dao.dart' show OcrFullVecDao;
import 'enrich_budget.dart';

/// 生产压缩入口（测试经 debugCompressWithFile 缝替换）。
Future<Uint8List?> _compressWithFile(
  String path, {
  required int minWidth,
  required int minHeight,
  required int inSampleSize,
  required int quality,
  required int rotate,
  required bool autoCorrectionAngle,
  required CompressFormat format,
}) =>
    FlutterImageCompress.compressWithFile(
      path,
      minWidth: minWidth,
      minHeight: minHeight,
      quality: quality,
      format: format,
      inSampleSize: inSampleSize,
      rotate: rotate,
      autoCorrectionAngle: autoCorrectionAngle,
    );

/// enrich 待处理判据（2026-09-19 换模后提取版；2026-09-23 重开视觉泳道）：
/// enrich = OCR + 视觉泳道，但主判据仍是 ocr 行缺位——视觉缺位由
/// vectorize 阶段 donePhotoIds 自管幂等补。tag 由 tags 阶段自管
/// （历史上「四表任一缺」判据曾致永久重跑，勿回退）。
List<PhotoMeta> computeEnrichTodo({
  required List<PhotoMeta> metas,
  required Set<String> ocrDone,
}) =>
    [
      for (final m in metas)
        if (m.thumbPath != null && !ocrDone.contains(m.id)) m,
    ];

/// 批级流式 enrich 队列（Q0 边扫边用，2026-11-21）：只活在一次扫描会话内，
/// 有界 [capacity]，新页入队超限即丢最旧 id（drop-oldest）。理由=enrich 恒为
/// 瓶颈（≈4/s vs 扫描 12.5-13.3/s），背压会让扫描阻塞在 enrich 上、把「边扫
/// 边用」变成更慢的串行；扫描末尾有一轮全表 enrich todo 兜底，丢掉的 id
/// 不会永久漏处理。入队以页为原子单位，已有 id 自动去重（重扫页/重复提交）。
class StreamEnrichQueue {
  StreamEnrichQueue({this.capacity = 400});

  final int capacity;
  final Queue<String> _ids = Queue<String>();
  final Set<String> _pending = <String>{};

  Completer<void>? _wake;
  bool closed = false;

  int get length => _ids.length;
  bool get isEmpty => _ids.isEmpty;

  /// worker 空队列时在此等新页/关闭信号；非空闲或已关闭立即返回。
  Future<void> nextChange() {
    if (!isEmpty || closed) return Future<void>.value();
    return (_wake ??= Completer<void>()).future;
  }

  void _signal() {
    final w = _wake;
    _wake = null;
    w?.complete();
  }

  /// 返回本次真正新入队的 id（已有/已处理过的跳过）。
  List<String> enqueue(Iterable<String> ids) {
    final added = <String>[];
    for (final id in ids) {
      if (_pending.contains(id)) continue;
      _ids.addLast(id);
      _pending.add(id);
      added.add(id);
    }
    while (_ids.length > capacity) {
      _pending.remove(_ids.removeFirst());
    }
    if (added.isNotEmpty) _signal();
    return added;
  }

  /// 取一批（最多 [max] 个）交给 worker；只有在 worker 真接手后这些 id
  /// 才离开队列（失败照片由 DB todo 兜底，不重试入队）。
  List<String> takeBatch({int max = 100}) {
    final n = max < _ids.length ? max : _ids.length;
    final batch = <String>[];
    for (var i = 0; i < n; i++) {
      final id = _ids.removeFirst();
      _pending.remove(id);
      batch.add(id);
    }
    return batch;
  }

  /// 扫描终态收口：唤醒等待中的 worker 并令其排空后退出。
  void close() {
    closed = true;
    _signal();
  }

  void clear() {
    _ids.clear();
    _pending.clear();
  }
}

/// [_runCore] 的状态出口：整轮写真实 notifier state；批级 worker 只写私有
/// 快照，绝不重置/覆盖 UI 正在展示的全轮 EnrichState/progress。
/// 批级 worker 复用的一次性表快照：流式槽位启动时取一次，穿透 [_runCore]，
/// 消除每张照片重读 skipMap/faceIds。metas 不快照——流式照片按主键现查，
/// 槽位启动后新入库的照片也能即时 enrich。整轮 [_run] 不传快照，行为逐字不变。
class _EnrichTablesSnapshot {
  _EnrichTablesSnapshot({
    required this.skipMap,
    required this.faceIds,
    required this.doneSet,
    required this.mode,
  });

  final Map<String, String> skipMap;
  final Set<String> faceIds;
  final Set<String> doneSet;
  final ActiveMode mode;
}

class _EnrichRunCtx {
  _EnrichRunCtx(this.batch, this._read, this._write, {this.tables});
  final bool batch;
  final EnrichState Function() _read;
  final void Function(EnrichState) _write;
  /// 仅批级 worker 传入；整轮为 null 时 [_runCore] 自取全表。
  final _EnrichTablesSnapshot? tables;
  EnrichState get state => _read();
  set state(EnrichState value) => _write(value);
}

/// 进度快照（2026-11-08 首开修复 D2/R1）：分母=库内活照片总数（固定的
/// 本轮快照），起点=跨重启累计完成数（totalAll − 本轮 todo）。todoLength
/// 是调用方已按同一 per-mode 判据算好的列表长度，helper 只做一次减法、
/// 不重算判据——避免快照与终态校准双源。
({int doneBase, int totalAll}) enrichProgressSnapshot({
  required int totalAll,
  required int todoLength,
}) =>
    (doneBase: totalAll - todoLength, totalAll: totalAll);

/// 与启动快照/终态校准共用的唯一 per-mode todo 判据（M2-B1 双源问题根因）。
/// 云档=ocr 行缺位；本地档=三班 done 集派生的缺位，两者都再经
/// computeEnrichTodo 的缩略图门（无 thumb 恒不入 todo、分母仍计它）。
List<PhotoMeta> enrichTodoFor({
  required List<PhotoMeta> metas,
  required Set<String> doneSet,
}) =>
    computeEnrichTodo(metas: metas, ocrDone: doneSet);

/// 本地档按同一判据重算 done 集（终态校准与启动共用）。
Set<String> enrichDoneSetFor({
  required AppDatabase db,
  required List<PhotoMeta> metas,
  required ActiveMode mode,
  required bool localOcrInstalled,
  required bool localFaceInstalled,
}) {
  if (mode == ActiveMode.cloud) return db.ocrMeta.donePhotoIds();
  return localDoneIds(
    metas: metas,
    vecIds: db.visualVec.loadIds(),
    ocrIds: db.ocrMeta.donePhotoIds(),
    faceIds: db.faceDao.faceMetaIds(),
    ocrInstalled: localOcrInstalled,
    faceInstalled: localFaceInstalled,
  );
}

/// 本地档三班 done 判据（2026-10-31 reface 假完成根因修）：photo 完成=
/// 每个已装班都齐——visual_vec ∧(OCR 班已装→ocr_meta)∧(人脸班已装→
/// photo 域 face_meta)。班未装不计入要求（否则 todo 永不清零=永久重跑）。
/// 云档不走路径（ocr 行主判据，见 computeEnrichTodo 注释——勿动）。
Set<String> localDoneIds({
  required List<PhotoMeta> metas,
  required Set<String> vecIds,
  required Set<String> ocrIds,
  required Set<String> faceIds,
  required bool ocrInstalled,
  required bool faceInstalled,
}) =>
    {
      for (final m in metas)
        if (vecIds.contains(m.id) &&
            (!ocrInstalled || ocrIds.contains(m.id)) &&
            (m.modality != MediaModality.photo ||
                !faceInstalled ||
                faceIds.contains(m.id)))
          m.id,
    };

/// 单张 done 判定（O(1) 索引查找，替代全表扫描）。
/// 与 `enrichDoneSetFor` / `localDoneIds` 判据完全一致：
/// - 云档：ocr_meta 行存在且 status IN ('done','imported')
/// - 本地档：visual_vec 存在 ∧ (OCR 班已装→ocr_meta done) ∧ (人脸班已装→face_meta done)
///
/// 用途：流式 enrich 槽位池逐张落行核验（避免每张都全表扫描 done 集）。
bool enrichDoneForId({
  required AppDatabase db,
  required String photoId,
  required MediaModality modality,
  required ActiveMode mode,
  required bool localOcrInstalled,
  required bool localFaceInstalled,
}) {
  if (mode == ActiveMode.cloud) {
    return db.ocrMeta.hasDone(photoId);
  }
  // 本地档：三班 done 判据（与 localDoneIds 一致）
  if (!db.visualVec.hasPhotoId(photoId)) return false;
  if (localOcrInstalled && !db.ocrMeta.hasDone(photoId)) return false;
  if (modality == MediaModality.photo &&
      localFaceInstalled &&
      !db.faceDao.hasDone(photoId)) {
    return false;
  }
  return true;
}

/// 补扫门控（2026-10-17，纯函数可测，仿 computeEnrichTodo 先例）：
/// 上一轮有成功且有失败=故障是**间歇的**→值得当轮补扫；整轮全败=硬
/// 故障窗→停（禁串行续踩烧配额，与 429 abort 原则同源）；零失败=收敛。
/// 轮数上限由调用方持有（现 2 轮）。
/// 2026-10-27 生产实证：ocr 泳道 partial（HTTP 200 但 `partial:['ocr:...']`
/// 优雅降级）同样视作间歇性故障，计入补扫（done=143 只落 18 行的假象根治）。
/// 2026-11-10 T15：429 限流（rateLimitedCount>0）一律不补扫——同一配额
/// 窗口内重打只会更糟，留待下轮管线自然重试。
bool enrichShouldResweep({
  required int lastRoundOk,
  required int failedCount,
  int lanePartialCount = 0,
  int rateLimitedCount = 0,
}) =>
    (failedCount > 0 || lanePartialCount > 0) &&
    lastRoundOk > 0 &&
    rateLimitedCount == 0;

/// 上传转码判据（2026-11-15 HEIF 伪装 .jpg 根修）：长边超阈值 OR 文件头
/// 非 JPEG/PNG 魔数→需转码。纯函数可测，调用方嗅探文件头 16 字节传入。
/// 短头（<4 字节）无法识别→保守判 true（走转码/兜底）。
bool uploadNeedsTranscode(Uint8List head, int long, int longEdge) {
  if (long > longEdge) return true;
  if (head.length < 4) return true;
  // JPEG: FF D8 FF
  if (head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF) return false;
  // PNG: 89 50 4E 47
  if (head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E && head[3] == 0x47) return false;
  return true;
}

/// JPEG 头判定（FF D8 FF）：tallUploadDecision 与 uploadNeedsTranscode 共用。
bool isJpegHead(Uint8List head) =>
    head.length >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF;

/// 长图转码长边（像素预算封顶）：min(longEdge, 18M ~/ shortEdge)。
int tallTargetLong(int long, int short) =>
    long < AppConfig.enrichTallPixelBudget ~/ short
        ? long
        : AppConfig.enrichTallPixelBudget ~/ short;

/// 长图上传决策（2026-11-16 长图 OCR 修复批 S3）：aspect > gate 且 w,h>0 时
/// 返回决策；否则 null=走现状 1280 转码路径。
/// - original：JPEG 原文件 ≤6MiB 且 w*h ≤18M → 直传原字节，跳过转码
/// - transcode：否则转码，targetLong = min(longEdge, 18M~/shortEdge)
/// R2 不变式：返回的 (w,h) 必须与 bytes 实际像素一致。
({String mode, int targetLong})? tallUploadDecision(
  int w,
  int h,
  int sourceBytes,
  bool isJpeg,
) {
  if (w <= 0 || h <= 0) return null;
  final long = w > h ? w : h;
  final short = w > h ? h : w;
  final aspect = long / short;
  if (aspect <= AppConfig.enrichTallAspectGate) return null;
  // 原图直传三条件：JPEG + ≤6MiB + 像素在预算内
  if (isJpeg &&
      sourceBytes <= AppConfig.enrichTallUploadCapBytes &&
      w * h <= AppConfig.enrichTallPixelBudget) {
    return (mode: 'original', targetLong: long);
  }
  // 转码：长边按像素预算封顶
  final targetLong = tallTargetLong(long, short);
  return (mode: 'transcode', targetLong: targetLong);
}

/// 429 退避硬上界（#98）：服务端 Retry-After 无上界，钳到 30s 保取消窗。
const Duration _kMax429Backoff = Duration(seconds: 30);

enum EnrichPhase { idle, running, done, error, gated }

class EnrichState {
  const EnrichState({
    this.phase = EnrichPhase.idle,
    this.done = 0,
    this.total = 0,
    this.failed = 0,
    this.doneBase = 0,
    this.totalAll = 0,
    this.stageStartedAtMs,
    this.error,
    this.cancelRequested = false,
    this.cancelled = false,
    this.skipReason,
  });

  final EnrichPhase phase;
  /// 本轮 DB 派生的累计完成数（只计本轮 todo 里已落行的照片，单调）。
  final int done;
  /// 本轮 API 张数（reps.length；语义不动，旧 provider 兜底用）。
  final int total;
  final int failed;
  /// 库内已完成基数（totalAll − 本轮 todo），跨重启由 DB 重派生。
  final int doneBase;
  /// 库内活照片总数快照（分母固定，运行中入库的新照片重启后对齐）。
  final int totalAll;

  /// 本轮 enrich 起步时刻（epochMs；null=本轮没跑）。
  /// S9（对抗审查，2026-11-10）：ETA 速率必须只用**本轮**的 (耗时, 完成数)。
  /// 旧实现拿管线级 startedAt（整轮起点，跨阶段）除以 doneBase+done
  /// （库内累计）——断点续跑/成熟库增量时「约剩 1 秒」与真实全无关系。
  final int? stageStartedAtMs;
  final String? error;
  final bool cancelRequested;

  /// 本轮终态「已取消」标记（#31）：取消的终态与成功完成同为 done 相位，
  /// 旧实现取消后终端状态与全量成功逐字段相同，下游只能读出「enrich 完成」
  /// （取消 2000 张跑完 200 张 → 管线照常走后续阶段）。此标记让消费方
  /// 可区分「真跑完」与「中途取消、剩余留 todo」。
  final bool cancelled;

  /// 本轮「一张都没处理」的原因（门控/档位绊线/模型缺失），用户可读中文。
  /// null = 正常跑了或没事发生。说谎镜 F1（2026-11-10）：此前三条零工作
  /// 出口都共用 done 的形状，管线照常走完并弹「照片整理完成」——用户在
  /// 未插电/未连 Wi-Fi/模型缺失时被告知整理完了，而新照片零向量零 OCR，
  /// 下次开 App 重跑再弹一次。管线据此把整轮落 error 而非 done。
  final String? skipReason;

  EnrichState copyWith({
    EnrichPhase? phase,
    int? done,
    int? total,
    int? failed,
    int? doneBase,
    int? totalAll,
    int? stageStartedAtMs,
    String? error,
    bool? cancelRequested,
    bool? cancelled,
    String? skipReason,
  }) =>
      EnrichState(
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
        failed: failed ?? this.failed,
        doneBase: doneBase ?? this.doneBase,
        totalAll: totalAll ?? this.totalAll,
        stageStartedAtMs: stageStartedAtMs ?? this.stageStartedAtMs,
        error: error ?? this.error,
        cancelRequested: cancelRequested ?? this.cancelRequested,
        cancelled: cancelled ?? this.cancelled,
        skipReason: skipReason ?? this.skipReason,
      );
}

/// 本地档 enrich 会话（纯状态机，可独立测试）。
///
/// 门控+取消+进度：沿扫描取消批 idiom。
/// - 门控：charging/wifi 不满足 → gated 态，不进 running
/// - 取消：requestCancel() 幂等，批边界轮询，当前张完成后停
/// - 进度：逐张 done/failed 更新
/// - 取消=正常终态 done（非 error），cancelRequested 终态复位 false
class LocalEnrichSession {
  LocalEnrichSession({
    required this.runner,
    this.gateFn,
  });

  final LocalEnrichRunner runner;
  final Future<({bool charging, bool wifi})> Function()? gateFn;

  /// 本轮在途 Future：并发 start() 共享同一结果，不返空列表假成功。
  Future<List<String>>? _inFlight;

  EnrichState state = const EnrichState();

  /// 请求取消（幂等）。仅 running 时可置位。
  void requestCancel() {
    if (state.phase != EnrichPhase.running) return;
    if (state.cancelRequested) return;
    state = state.copyWith(cancelRequested: true);
    debugPrint('[local-enrich] cancel requested');
  }

  /// 启动本地 enrich。返失败 id 列表。
  ///
  /// 并发门控：最多 kLocalEnrichConcurrency 个 worker 同时执行。
  /// 温度节流：WARM+ 并发减半（最低 1）。
  Future<List<String>> start({
    required List<String> photoIds,
    required List<String> imagePaths,
  }) async {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;
    // #13：相位同步置 running 封住并发窗口，且不再落在 await 之后。
    state = EnrichState(
      phase: EnrichPhase.running,
      total: photoIds.length,
      cancelRequested: false,
    );
    final run = _runLocal(photoIds: photoIds, imagePaths: imagePaths);
    _inFlight = run;
    try {
      return await run;
    } catch (_) {
      // 任何未及终态的异常（门控平台通道等）都复位相位，禁止卡 running。
      if (state.phase == EnrichPhase.running) {
        state = const EnrichState(phase: EnrichPhase.idle);
      }
      rethrow;
    } finally {
      _inFlight = null;
    }
  }

  Future<List<String>> _runLocal({
    required List<String> photoIds,
    required List<String> imagePaths,
  }) async {
    // 门控校验
    if (gateFn != null) {
      final gate = await gateFn!();
      if (!gate.charging || !gate.wifi) {
        // 启动窗取消优先于门控终态（#43）：门控 await 期间来的取消请求
        // 不被 gated 态顶掉/残留，cancelled 终态如实收口。
        if (state.cancelRequested) {
          state = const EnrichState(phase: EnrichPhase.done, cancelled: true);
          debugPrint('[local-enrich] 取消生效于门控等待窗，本轮不跑');
          return [];
        }
        debugPrint('[local-enrich] gate tripped: charging=${gate.charging} wifi=${gate.wifi}');
        state = const EnrichState(phase: EnrichPhase.gated);
        return [];
      }
    }

    debugPrint('[local-enrich] start total=${photoIds.length}');

    final failed = <String>[];
    var doneCount = 0;
    var cursor = 0;

    // 并发上限（温度节流）。
    final maxConcurrency =
        ThermalMonitor.instance.concurrencyLimit(kLocalEnrichConcurrency);
    debugPrint('[local-enrich] concurrency=$maxConcurrency');

    // Worker pool：每个 worker 从 cursor 取下一张，直到用完或取消。
    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= photoIds.length) break;
        if (state.cancelRequested) break;

        final photoId = photoIds[i];
        final imagePath = imagePaths[i];

        try {
          final result = await runner.enrichOne(
            photoId: photoId,
            imagePath: imagePath,
          );
          // 检查 partial 失败（沿 vis: 前缀约定）
          if (result.partial.any((p) => p.startsWith('vis:'))) {
            failed.add(photoId);
          }
          doneCount++;
        } catch (e) {
          debugPrint('[local-enrich] error $photoId: $e');
          failed.add(photoId);
          doneCount++;
        }

        // 进度更新
        state = state.copyWith(
          done: doneCount,
          failed: failed.length,
        );

        // logcat 进度
        if (doneCount % 10 == 0 || doneCount == photoIds.length) {
          debugPrint('[local-enrich] progress $doneCount/${photoIds.length}');
        }
      }
    }

    // 启动 maxConcurrency 个 worker。
    final workers = <Future<void>>[
      for (var w = 0; w < maxConcurrency && w < photoIds.length; w++)
        worker(),
    ];
    await Future.wait(workers);

    // 取消=正常终态 done（非错误）。cancelRequested 随终态快照清除，
    // cancelled 留终态标记供下游区分取消与真完成（#31）。
    final cancelled = state.cancelRequested;
    state = state.copyWith(
      phase: EnrichPhase.done,
      cancelled: cancelled,
      cancelRequested: false,
    );
    debugPrint('[local-enrich] done=$doneCount failed=${failed.length}');

    return failed;
  }
}

class EnrichController extends Notifier<EnrichState> {
  EnrichClient? _client;
  bool _debugClientInjected = false;
  LocalEnrichRunner? _localRunner;
  LocalFaceClient? _localFaceClient;
  /// 本轮在途 Future：并发 start() 共享同一结果，不返空列表假成功。
  Future<List<String>>? _inFlight;
  // Q0 批级 worker：私有状态出口 + 单活锁，绝不写全局 EnrichState。
  EnrichState _batchState = const EnrichState();
  bool _streamWorkerActive = false;
  Completer<void>? _streamWorkerExited;
  // 2026-10-31 三班 done 判据：runner init 时快照当前装班状态，doneSet 站点可读
  bool _localOcrInstalled = false;
  bool _localFaceInstalled = false;
  // T24 三汇②：facesDir 进程内单次解析缓存（原先三处逐张
  // getApplicationSupportDirectory）。
  String? _facesDirCache;
  // 测试缝：云档 ramp（48/8/8/15 生产常量零改动，D1）。
  // null=生产直读 AppConfig；测试经此缝传小步长/零延迟免 ≥75s。
  ({int target, int start, int step, Duration interval})? _debugRamp;
  // A1 测试缝：注入可捕获的 OOM 类异常，验证 per-run latch；生产恒 false。
  bool _debugThrowOomOnce = false;
  /// A1 测试缝：上一轮实际 spawn 的 worker 数（验证 OOM latch 减半）。
  @visibleForTesting
  int lastSpawnedWorkers = 0;

  /// S9 批末合并：本批已成功摄入的脸数；四个结束路径原子读+清零。
  int _faceIngestedCount = 0;
  /// S9 测试缝：公共可注入服务；生产路径仅在 null 时写入真实服务。
  @visibleForTesting
  FaceService? debugFaceMergeService;
  @visibleForTesting
  set debugFaceIngestedCount(int n) => _faceIngestedCount = n;

  /// 测试注入云档客户端（R5）；`_client ??= EnrichClient()` 不得覆盖注入值。
  @visibleForTesting
  set debugClient(EnrichClient c) {
    _client = c;
    _debugClientInjected = true;
  }

  /// 测试覆写云档 ramp（target/start/step/interval 四值一缝，生产读 AppConfig）。
  @visibleForTesting
  set debugRamp(({int target, int start, int step, Duration interval})? r) =>
      _debugRamp = r;

  /// 注入一次可捕获的 OOM 类异常（只影响下一次 enrichOne 调用）。
  @visibleForTesting
  set debugThrowOomOnce(bool v) => _debugThrowOomOnce = v;

  /// 测试缝：仅替换原生压缩调用（平台通道在单测里不可用）。生产恒走
  /// FlutterImageCompress.compressWithFile；注入值仍经过 nativeCompressGate。
  @visibleForTesting
  Future<Uint8List?> Function(
    String path, {
    required int minWidth,
    required int minHeight,
    required int inSampleSize,
    required int quality,
    required int rotate,
    required bool autoCorrectionAngle,
    required CompressFormat format,
  })? debugCompressWithFile;

  /// 测试注入本地 runner（FIX 1 dispatch 测试入口）。
  @visibleForTesting
  set debugLocalRunner(LocalEnrichRunner? r) => _localRunner = r;

  /// 测试注入本地人脸客户端（Task 2 2026-10-31）。
  @visibleForTesting
  set debugLocalFaceClient(LocalFaceClient? c) => _localFaceClient = c;

  /// U8 家族统一释放口：provider 销毁、分词器补装重建、人脸班装败回退
  /// 全部经此路，避免只置空不 dispose 留下 ORT session（:760/:767 同族）。
  void _releaseLocalFaceClient() {
    _localFaceClient?.dispose();
    _localFaceClient = null;
  }

  @override
  EnrichState build() {
    ref.onDispose(() {
      _client?.close();
      _releaseLocalFaceClient();
    });
    return const EnrichState();
  }

  /// 检查 enrich 门控（charging/wifi）。平台异常时默认允许（不阻塞 enrich）。
  Future<({bool charging, bool wifi})> _checkEnrichGate() async {
    try {
      const channel = MethodChannel('album/gate');
      final result = await channel.invokeMethod<Map>('check');
      if (result != null) {
        return (
          charging: result['charging'] as bool? ?? true,
          wifi: result['wifi'] as bool? ?? true,
        );
      }
    } catch (e) {
      // #212：debugPrint 在 release 不被剥离（debugPrintThrottled 直落
      // print），异常文本含服务端响应体/文件路径——一律 kDebugMode 门控。
      if (kDebugMode) debugPrint('[album-enrich] gate check failed: $e, defaulting to allow');
    }
    return (charging: true, wifi: true);
  }

  /// A 曲线（`.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`）
  /// enrich 期 Native Heap 595,601 KB 与 48 worker 并发上传/响应驻留：
  /// 32MiB 全局 in-flight 预算 + 每请求 1MiB 响应预留 + 2MiB 单图护栏。
  /// 48 worker future 仍全部存在，只在此排队等准入（D1 常量零改动）。
  ByteBudgetGate uploadBudget = ByteBudgetGate(
    budgetBytes: AppConfig.enrichInFlightBudgetBytes,
    maxConcurrent: AppConfig.enrichConcurrency,
  );

  /// A 曲线（`.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`）
  /// enrich 期 Native Heap 204,215→595,601 KB、75 次 NativeAlloc GC、5 次
  /// ExifInterface 整文件读：原生压缩 permit=4 + 64MiB 源字节预算（§8.2），
  /// 并把整文件 EXIF readBytes 换成 MediaStore 度数显式 rotate。
  final NativeCompressGate nativeCompressGate = NativeCompressGate();

  /// 上传字节准备：长边 1280 JPEG（P0「中图」口径）。返回 (bytes, w, h)。
  /// 非 JPEG/PNG 容器（HEIF 伪装 .jpg 等）不论尺寸一律过原生转码（2026-11-15 卡两张根修）。
  /// 压缩失败（HEIC/损坏）→ HEIC 用 512 thumb，其余读原文件
  /// （≤1280 的图本身小；宽高缺失的坏行走原文件直传）。
  Future<(Uint8List, int, int)> _uploadBytesFor(
      File file, PhotoMeta m) async {
    final w0 = m.width, h0 = m.height;
    final long = w0 >= h0 ? w0 : h0;
    final sourceBytes = file.lengthSync();

    // 嗅探文件头 16 字节，识别非 JPEG/PNG 容器（HEIF 伪装 .jpg 等）
    final Uint8List head;
    {
      final raf = file.openSync();
      try {
        head = raf.readSync(16);
      } finally {
        raf.closeSync();
      }
    }

    // 长图决策（2026-11-16 S3）：aspect > 2.0 且 w,h>0 时走大图上传通道
    final tallDecision = tallUploadDecision(w0, h0, sourceBytes, isJpegHead(head));
    final isTallOriginal = tallDecision != null && tallDecision.mode == 'original';

    if (isTallOriginal) {
      // 原图直传：保留 >64MB 守卫
      if (sourceBytes > AppConfig.compressSourceCapBytes) {
        final fb = await _thumbFallback(m, long);
        if (fb != null) return fb;
        throw StateError('源文件过大且无缩略图: ${m.id}');
      }
      // 直传原字节（original 模式已保证 ≤6MiB + 像素预算内）
      return (await file.readAsBytes(), w0, h0);
    }

    // 长图 transcode：用 targetLong 替代 1280
    final useTallTranscode = tallDecision != null && tallDecision.mode == 'transcode';
    final effectiveLongEdge = useTallTranscode
        ? tallDecision.targetLong
        : AppConfig.enrichUploadLongEdge;
    final effectiveUploadCap = useTallTranscode
        ? AppConfig.enrichTallUploadCapBytes
        : AppConfig.enrichPerPhotoUploadCapBytes;

    // 长图强制转码（6-8MiB tall JPEG 和 tall PNG 都走 compress 而非 512 thumb / raw upload）
    final needsTranscode = useTallTranscode || uploadNeedsTranscode(head, long, effectiveLongEdge);

    if (needsTranscode) {
      if (w0 > 0 && h0 > 0) {
        final lower = file.path.toLowerCase();
        final heic = lower.endsWith('.heic') || lower.endsWith('.heif');
        // D2 (2026-10-26): 大文件守卫——>64MB 跳过 compressWithFile，走 thumb 兜底
        final tooBig = sourceBytes > AppConfig.compressSourceCapBytes;
        if (!tooBig) {
          Uint8List? c;
          ({int outWidth, int outHeight})? out;
          // T2：acquire 必须在 try 内，finally 按 acquired 守卫——
          // 否则 acquire 自身或此间新增行抛错时 permit 永久漏账，
          // _active 只涨不跌→全队列卡死→管线 running 不归。
          int rotation = m.orientation ?? 0;
          var acquired = false;
          try {
            await nativeCompressGate.acquire(sourceBytes);
            acquired = true;
            // 旋转只认 MediaStore 度数：exif 包把 Orientation 映射为文本，
            // readExifData 的数字解析恒空，128KB 头部回退是生产死代码。
            final params = compressParams(
              width: w0,
              height: h0,
              orientation: rotation,
              longEdge: effectiveLongEdge,
            );
            out = (outWidth: params.outWidth, outHeight: params.outHeight);
            c = await (debugCompressWithFile ?? _compressWithFile)(
              file.path,
              minWidth: params.minWidth,
              minHeight: params.minHeight,
              quality: 85,
              format: CompressFormat.jpeg,
              inSampleSize: params.inSampleSize,
              rotate: params.rotate,
              autoCorrectionAngle: false,
            );
          } catch (_) {/* 落到兜底 */}
          finally {
            if (acquired) nativeCompressGate.release(sourceBytes);
          }
          // 单图硬护栏：压缩结果过大也不进 48 路 multipart，走既有 thumb。
          if (c != null && c.isNotEmpty && out != null) {
            if (c.length <= effectiveUploadCap) {
              // 输出尺寸恒为 longEdge 口径返回值（inSampleSize 只降解码内存，
              // 插件仍按 minWidth/minHeight 缩到目标长边；90/270 保持旧返回语义）。
              return (c, out.outWidth, out.outHeight);
            }
            final fb = await _thumbFallback(m, long);
            if (fb != null) return fb;
          }
        }
        // HEIC 兜底：平台压缩失败时用既有 512 thumb。
        if (heic) {
          final fb = await _thumbFallback(m, long);
          if (fb != null) return fb;
        }
      }
      // 转码失败或跳过（w0/h0 无效）→ thumb 兜底，再无 thumb 则终态错误
      final fb = await _thumbFallback(m, long);
      if (fb != null) return fb;
      throw StateError('无法转码且无缩略图: ${m.id}');
    }

    // 仅当 head sniff 判定 JPEG/PNG 时可达此路径
    // D2 (2026-10-26): 大文件守卫——>64MB 跳过 readAsBytes，走 thumb 兜底。
    // 单图硬护栏：原图整读也不得越过单图额度（长图 6MiB / 非长图 2MiB）。
    if (sourceBytes > AppConfig.compressSourceCapBytes ||
        sourceBytes > effectiveUploadCap) {
      final fb = await _thumbFallback(m, long);
      if (fb != null) return fb;
      throw StateError('源文件过大且无缩略图: ${m.id}');
    }
    return (await file.readAsBytes(), w0, h0);
  }

  /// thumb 兜底（T24 三汇③：>64MB 守卫与 HEIC 分支双份抽取）：读既有
  /// 512 thumb 并按长边缩宽高；无可用 thumb → null（调用方走各自后续）。
  Future<(Uint8List, int, int)?> _thumbFallback(PhotoMeta m, int long) async {
    final t = m.thumbPath;
    if (t != null && File(t).existsSync()) {
      final bytes = await File(t).readAsBytes();
      // 宽高缺失的坏行（width/height=0）走原文件直传，不用 0 作除数。
      final s = long > 0 ? 512 / long : 1.0;
      return (bytes, (m.width * s).round(), (m.height * s).round());
    }
    return null;
  }

  /// facesDir 单次解析（T24 三汇②：提出 worker 循环——原先三处逐张
  /// getApplicationSupportDirectory，现进程内首次解析后复用；失败不缓存）。
  Future<String> _resolveFacesDir() async {
    final cached = _facesDirCache;
    if (cached != null) return cached;
    return _facesDirCache = await FaceService.defaultFacesDir();
  }

  /// face-ingest 三汇（T24 三汇②，计划签名 `_ingestFacesFor(db, photoId,
  /// faces, w, h)`）：local/video/image 三处只有 client（local=ortClient、
  /// 云档=传 null）与 face 映射不同，落库核心一致。
  Future<void> _ingestFacesFor(AppDatabase db, String photoId,
      List<EnrichFace> faces, int w, int h,
      {FaceOrtClient? client}) async {
    // ingestFaces 不需要 client（只写库不调 ORT），传 null。
    final faceSvc = FaceService(db, client, await _resolveFacesDir());
    await faceSvc.ingestFaces(photoId, faces, w, h);
    if (faces.isNotEmpty) {
      _faceIngestedCount += faces.length;
      debugFaceMergeService ??= faceSvc;
    }
  }

  /// 请求取消本轮 enrich（T24 B-R9，沿 IngestController/LocalEnrichSession
  /// 取消 idiom）：幂等；仅 running 态置位（非 running no-op）。生效点在
  /// sweepRound worker 循环顶（张边界轮询），在途张完成后停；取消=正常
  /// 终态 done（非 error），旗标随终态快照复位。
  void requestCancel() {
    if (state.phase != EnrichPhase.running) return;
    if (state.cancelRequested) return;
    state = state.copyWith(cancelRequested: true);
    debugPrint('[album-enrich] cancel requested');
  }

  /// 启动 enrich 流程。返回失败 id 列表（空 = 全成功）。
  ///
  /// [onBatchDone] 每完成 300 张照片调用一次，用于流式触发增量聚类与事件索引（A2 2026-10-23）。
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;
    // 整对象替换是唯一能清 error/skipReason/stageStartedAtMs 的通道
    // （copyWith 对 nullable 用 ?? this.* 永远清不掉，#327 不变式）：每轮
    // start 从干净快照起跑，上一轮的 error/skipReason 不会泄漏进本轮终态。
    state = const EnrichState(phase: EnrichPhase.running); // 顺带清 skipReason
    debugPrint('[album-enrich] start');
    final run = _run(limit: limit, onBatchDone: onBatchDone);
    _inFlight = run;
    try {
      final result = await run;
      final svc = debugFaceMergeService;
      final n = _faceIngestedCount;
      if (n > 0 && svc != null) {
        _faceIngestedCount = 0;
        debugFaceMergeService = null;
        svc.runCentroidMergePass();
        debugPrint('[album-enrich] face-merge batch done');
      }
      return result;
    } finally {
      _inFlight = null;
    }
  }

  /// 唯一执行体：启动前的 prefs/DB await 也在 try 内，任何异常都落 error
  /// 并原样抛出，相位不再永久钉在 running（#13）。
  Future<List<String>> _run({int? limit, void Function()? onBatchDone}) async {
    final ctx = _EnrichRunCtx(
        false, () => state, (v) => state = v);
    try {
      return await _runCore(ctx,
          limit: limit, onBatchDone: onBatchDone);
    } catch (e) {
      ctx.state = ctx.state.copyWith(
          phase: EnrichPhase.error,
          error: e.toString(),
          cancelRequested: false);
      if (kDebugMode) debugPrint('[album-enrich] error: $e');
      final svc = debugFaceMergeService;
      final n = _faceIngestedCount;
      if (n > 0 && svc != null) {
        _faceIngestedCount = 0;
        debugFaceMergeService = null;
        svc.runCentroidMergePass();
        debugPrint('[album-enrich] face-merge batch done');
      }
      rethrow;
    }
  }

  /// Q0 批级常驻 worker：复用 [_runCore] 的 skipMap/todo/upload/sweep 全部
  /// 逻辑，只处理 [ids] 指定集合，写私有 [_batchState] 而不是全局 EnrichState；
  /// 不碰 [start] 的 [_inFlight] 单飞门、不清零全轮进度。
  /// 队列关闭后排空剩余即退出；同一时刻只跑一个 worker，页提交只喂队列。
  /// 单活保护等待前任真正退出再接手：直接 return 会让新会话的队列无人消费
  /// （页提交静默丢批）。扫描终态在收口处已 await 前任，正常路径不触发等待。
  ///
  /// 2026-11-21 T6 槽位池重构：固定 AppConfig.enrichConcurrency (48) 个槽位，
  /// 每槽逐张取活、逐张结算进度——消除批栅栏（旧实现每 100 张一批全 await，
  /// 慢照片拖累整批）。槽位并发度与云档 ramp target 同源（AppConfig.enrichConcurrency），
  /// 单源不另起常量。
  Future<void> runStreamBatch(StreamEnrichQueue queue,
      {void Function(int done)? onProgress,
      void Function(int accountable)? onAccountable}) async {
    final predecessor = _streamWorkerExited?.future;
    if (predecessor != null) await predecessor;
    // 前任退出后才可接手；若等待期已有别的调用者接手，本调用让位。
    if (_streamWorkerActive) return;
    _streamWorkerActive = true;
    final exited = Completer<void>();
    _streamWorkerExited = exited;
    // P 用全局 DB 完成集相对本会话基线的差集派生（只认已落库的成功），
    // 不用「提交数−失败数」：dedup skip 成员、partial 泳道缺行、异常批
    // 与零工作出口都不会落行，旧算法会把它们全报成成功（P 虚报）。
    var reported = 0;
    var accountableCount = 0;
    // 槽位池启动基线：快照一次 done 集，后续只计基线外新落行的 id
    // （同一张重试不重数，天然单调）。
    final baselineDone = await _confirmedDoneCount();
    // dedup skip 集：槽位启动时加载一次（扫描会话内稳定，不逐张重读）。
    final db = await ref.read(appDatabaseProvider.future);
    final skipIds = db.dedupMerge.loadSkipMap().keys.toSet();
    try {
      // 槽位池：AppConfig.enrichConcurrency 个并发槽，每槽逐张取活。
      final slotCount = AppConfig.enrichConcurrency;
      final slots = <Future<void>>[];
      for (var i = 0; i < slotCount; i++) {
        slots.add(_runStreamSlot(
          queue: queue,
          baselineDone: baselineDone,
          skipIds: skipIds,
          onIdDone: () {
            reported++;
            onProgress?.call(reported);
          },
          onAccountable: (id) {
            final isAccountable =
                !baselineDone.contains(id) && !skipIds.contains(id);
            if (isAccountable) {
              accountableCount++;
              onAccountable?.call(accountableCount);
            }
          },
        ));
      }
      await Future.wait(slots);
      final svc = debugFaceMergeService;
      final n = _faceIngestedCount;
      if (n > 0 && svc != null) {
        _faceIngestedCount = 0;
        debugFaceMergeService = null;
        svc.runCentroidMergePass();
        debugPrint('[album-enrich] face-merge batch done');
      }
    } catch (e) {
      debugPrint('[album-enrich] 批级 enrich 失败（DB todo 自愈）: $e');
      final svc = debugFaceMergeService;
      final n = _faceIngestedCount;
      if (n > 0 && svc != null) {
        _faceIngestedCount = 0;
        debugFaceMergeService = null;
        svc.runCentroidMergePass();
        debugPrint('[album-enrich] face-merge batch done');
      }
    } finally {
      _streamWorkerActive = false;
      if (!exited.isCompleted) exited.complete();
      if (identical(_streamWorkerExited, exited)) _streamWorkerExited = null;
    }
  }

  /// 单槽位循环：从队列逐张取 id，处理，结算，直到队列关闭且空。
  Future<void> _runStreamSlot({
    required StreamEnrichQueue queue,
    required Set<String> baselineDone,
    required Set<String> skipIds,
    required void Function() onIdDone,
    required void Function(String id) onAccountable,
  }) async {
    final db = await ref.read(appDatabaseProvider.future);
    final mode = await ActiveModePrefs.current();
    // T2: 槽位启动时一次性取齐会话内稳定的表快照（skipMap/faceIds）。
    // metas 不在此列：每张按主键现查，扫后新提交的行不会被冻结快照漏掉。
    // baselineDone 是活引用：成功时槽位 add(id)，doneSet 随之更新。
    final tables = _EnrichTablesSnapshot(
      skipMap: db.dedupMerge.loadSkipMap(),
      faceIds: db.faceDao.faceMetaIds(),
      doneSet: baselineDone,
      mode: mode,
    );

    while (!queue.closed || !queue.isEmpty) {
      if (queue.isEmpty) {
        await queue.nextChange();
        continue;
      }
      final batch = queue.takeBatch(max: 1);
      if (batch.isEmpty) continue;
      final id = batch.first;
      onAccountable(id);
      // 已 done 或 skip：不落行、不计进度，留给全轮自愈/拷贝。
      if (baselineDone.contains(id) || skipIds.contains(id)) {
        continue;
      }
      try {
        final failed = await _runBatchOnce([id], tables: tables);
        if (failed.isEmpty) {
          // 成功落行：O(1) 单张检查是否真在 baseline 外新完成（防重复计数）。
          final meta = db.photoMeta.findById(id);
          if (meta != null) {
            final isDone = enrichDoneForId(
              db: db,
              photoId: id,
              modality: meta.modality,
              mode: mode,
              localOcrInstalled: _localOcrInstalled,
              localFaceInstalled: _localFaceInstalled,
            );
            if (isDone && !baselineDone.contains(id)) {
              baselineDone.add(id); // 防同槽重试重数
              onIdDone();
            }
          }
        } else {
          // 失败：留 todo 由全轮自愈，不重试入队。
          debugPrint(
              '[album-enrich] 槽位级 enrich 失败 1 张（$id），留 todo 由全轮自愈');
        }
      } catch (e) {
        // 单槽异常不杀其他槽：记日志，继续。
        debugPrint('[album-enrich] 槽位级 enrich 异常（$id）: $e');
      }
    }
  }

  /// A4 收尾解析出口：与批级 worker [baselineDone] 完全同源的完成集判据
  /// （含本地档模型安装旗标），供扫描会话的延期成员拷贝决策使用。
  Future<Set<String>> confirmedDoneIdsForGate() => _confirmedDoneCount();

  /// 当前库内已被 enrich 的 id 集合。批级 worker 的 P 只认 DB 真值，
  /// 与全轮 publishProgress / 终态校准共用 [enrichDoneSetFor] 判据。
  Future<Set<String>> _confirmedDoneCount() async {
    final db = await ref.read(appDatabaseProvider.future);
    final metas = db.photoMeta.listAll();
    return enrichDoneSetFor(
      db: db,
      metas: metas,
      mode: await ActiveModePrefs.current(),
      localOcrInstalled: _localOcrInstalled,
      localFaceInstalled: _localFaceInstalled,
    );
  }

  Future<List<String>> _runBatchOnce(List<String> ids,
      {_EnrichTablesSnapshot? tables}) async {
    final ctx = _EnrichRunCtx(true, () => _batchState,
        (v) => _batchState = v, tables: tables);
    try {
      return await _runCore(ctx, ids: ids);
    } catch (e) {
      debugPrint('[album-enrich] 批级 enrich 单批失败（DB todo 自愈）: $e');
      return [];
    }
  }

  /// 共用执行体。[ids]!=null=批级流式（空列表=批边界无新照片，直接返回；
  /// 非空只处理指定集合）；null=全轮。[ctx] 决定状态出口，批级绝不写真实
  /// notifier state。
  @visibleForTesting
  Future<List<String>> runBatchOnceForTest(List<String> ids) =>
      _runBatchOnce(ids);

  Future<List<String>> _runCore(_EnrichRunCtx ctx,
      {int? limit, void Function()? onBatchDone, List<String>? ids}) async {
    final batch = ctx.batch;
    lastSpawnedWorkers = 0;
    if (ids != null && ids.isEmpty) return [];
    try {
      // #43（零工作出口×取消）：setup await 期间来的取消请求优先于一切
      // 零工作出口——门控/档位绊线/缺模型/空 todo 的终态不得顶掉或残留
      // 取消旗标，命中即以 cancelled 终态如实收口（旗标复位不残留）。
      bool bailIfCancelled() {
        if (!ctx.state.cancelRequested) return false;
        ctx.state = const EnrichState(phase: EnrichPhase.done, cancelled: true);
        debugPrint('[album-enrich] 取消生效于启动窗，本轮零工作退出');
        return true;
      }

      // FIX 1: 读档一次（不逐照片读）
      final mode = await ActiveModePrefs.current();
      debugPrint('[album-enrich] mode=$mode');

      // T12: 模式/库一致性绊线——中途翻档污染门（进程存活期 prefs 翻转但 provider DB 不变）
      final db = await ref.read(appDatabaseProvider.future);
      final expectedFileName = await ActiveModePrefs.dbFileName();
      if (db.fileName != expectedFileName) {
        if (bailIfCancelled()) return [];
        debugPrint('[album-enrich] MODE-DB MISMATCH 拒绝启动: mode 文件=$expectedFileName provider 持有=${db.fileName}——进程内档位翻转过，重启 App 后再试');
        ctx.state = ctx.state.copyWith(
            phase: EnrichPhase.done,
            done: 0,
            failed: 0,
            skipReason: '本地/云端模式已切换，重启 App 后生效');
        return [];
      }

      // m11（安全批次 3）：开跑前清一次不可复活墓碑照片的人脸裁片（派生数据；照片本体不动；
      // 外部缺席墓碑可复活，不在 permanentTombstonedIds 内）。
      try {
        final n = FaceService.deleteCropsFor(
            await _resolveFacesDir(), db.photoMeta.permanentTombstonedIds());
        if (n > 0) debugPrint('[face-ingest] 清理墓碑裁片 $n 个');
      } catch (e) {
        debugPrint('[face-ingest] 墓碑裁片清理失败（跳过）: ${e.runtimeType}');
      }

      // 云档：懒加载 client + 预热；本地档：跳过
      final client = mode == ActiveMode.cloud ? _client ??= EnrichClient() : null;
      if (mode == ActiveMode.cloud) {
        // 冷启动预热（2026-09-17）：探一次聚合 FC（5s 超时、失败忽略——
        // 即使超时，被 FC hold 的请求也已触发 WeMM 实例加载，等价预热）。
        // 批级常驻 worker 跳过预热（全轮已预热/或本地模式不走此路）。
        if (!batch) await client!.health();
      } else {
        // 本地档：门控检查（charging/wifi）
        final gateResult = await _checkEnrichGate();
        if (!gateResult.charging || !gateResult.wifi) {
          if (bailIfCancelled()) return [];
          debugPrint('[local-enrich] gate tripped: charging=${gateResult.charging} wifi=${gateResult.wifi}');
          ctx.state = ctx.state.copyWith(phase: EnrichPhase.gated);
          return [];
        }

        // #211（装班标志一次性快照）：上轮分词器缺失而本轮已补下时，丢弃
        // 旧 runner 让下方懒加载重装——否则装班标志永远停在初装快照，
        // done 判据（要求 OCR 班行）与 runner 实际能力（无 textEmbed）脱节，
        // 补下后照旧零 OCR 直到重启。重检失败（平台通道等）保留既有快照，
        // 只是该轮不享受补装。
        if (_localRunner != null && !_localOcrInstalled) {
          try {
            final tokNow = await eggTokenizerPath();
            if (tokNow != null) {
              debugPrint('[album-enrich] 分词器已补下，重建本地 runner 装载 OCR 班');
              _localRunner = null;
              _releaseLocalFaceClient();
            }
          } catch (e) {
            if (kDebugMode) debugPrint('[album-enrich] tokenizer 重检失败，保留既有装班快照: $e');
          }
        }

        // 本地档：懒加载 runner（模型缺失→跳过整轮）
        if (_localRunner == null) {
          final paths = await localModelPaths();
          if (paths == null) {
            if (bailIfCancelled()) return [];
            debugPrint('[album-enrich] local 模型缺失（files/models/<space>/），本轮跳过 enrich');
            ctx.state = ctx.state.copyWith(
                phase: EnrichPhase.done,
                done: 0,
                failed: 0,
                skipReason: '本地模型缺失，请在设置→本地模型 中下载');
            return [];
          }

          // OCR 班依赖（Task 4：本地档 OCR 班接线）。egg 分词器缺失/错件→OCR 班整体不装（纯视觉班），视觉班不受累。
          HfTokenizer? eggTokenizer;
          final tokPath = await eggTokenizerPath();
          if (tokPath != null) {
            try {
              eggTokenizer = await loadEggTokenizer(path: tokPath);
            } catch (e) {
              if (kDebugMode) {
                debugPrint('[album-enrich] local egg tokenizer 身份失败，OCR 班不装: $e');
              }
            }
          } else {
            debugPrint('[album-enrich] local tokenizer 缺失（files/models/egg2/tokenizer.json），OCR 班不装');
          }

          final db = await ref.read(appDatabaseProvider.future);
          final ocrService = PaddleOcrNativeService();
          final ortClient = OrtClient(modelKey: 'egg2', modelPath: paths.text);
          final ocrFullVecDao = OcrFullVecDao(db.db, expectedDim: 768);

          // textEmbed 仅在 eggTokenizer 非 null 时构造
          EggTextEmbed? textEmbed;
          if (eggTokenizer != null) {
            textEmbed = EggTextEmbed(ortClient, eggTokenizer);
          }

          _localRunner = LocalEnrichRunner(
            embedder: EggVisionEmbed(
              visionModelPath: paths.vision,
              textModelPath: paths.text,
            ),
            photoTagDao: db.photoTag,
            visualVecStore: db.visualVec,
            ocrService: ocrService,
            textEmbedFn: textEmbed?.embed,
            ocrMetaDao: db.ocrMeta,
            ocrFullVecDao: ocrFullVecDao,
          );

          // 2026-10-31 三班 done 判据：OCR 班已装=分词器加载成功
          _localOcrInstalled = eggTokenizer != null;
        }

        // Task 2 (2026-10-31) + #211（装班标志一次性快照）：人脸班懒加载
        // （模型缺失→人脸班跳过不炸）——runner 初建与已建（上轮缺模型、
        // 本轮补下）两条路径共用此装班点，每轮重算不再被初装快照钉死。
        if (_localFaceClient == null) {
          try {
            _localFaceClient = LocalFaceClient();
            await _localFaceClient!.init();
          } catch (e) {
            if (e is StateError) {
              debugPrint('[album-enrich] local face models missing, face lane disabled: $e');
              _releaseLocalFaceClient();
            } else if (_localRunner == null) {
              rethrow; // runner 初建路径保持原语义：非缺模型异常照抛
            } else {
              // #211 补装路径：人脸班装不上不拖累本轮视觉班（vis 表已可落），
              // 下轮管线再试。
              if (kDebugMode) debugPrint('[album-enrich] local face lane 补装失败，本轮不装: $e');
              _releaseLocalFaceClient();
            }
          }
        }
        // 2026-10-31 三班 done 判据：人脸班已装=client 初始化成功
        _localFaceInstalled = _localFaceClient != null;
      }

      // A1 (2026-10-23): newest-first so recent photos light up first.
      // Q0 批级：只处理指定 id 集合。B6（2026-11-23）：按主键逐张现查，
      // 不再对槽位启动时的冻结 metas 快照过滤——扫描中后提交的行也能
      // enrich；逐张点查替代每张全表 listAll，保持 ids 批次顺序、
      // 剔除期间被软删的行。整轮路径不变。
      // 后续 skipMap/todo/upload/sweep 全链原样复用；批级跳过全库 health 预热
      // 与 dedup 成员拷贝（拷贝留给扫后全轮，避免批边界 race）。
      final snap = ctx.tables;
      final metas = batch && ids != null
          ? [
              for (final id in ids)
                if (db.photoMeta.findLiveById(id) case final PhotoMeta m) m,
            ]
          : db.photoMeta.listAll(newestFirst: true);
      // B2（Q0 定案）：批级 worker 不跑 stage1（粗筛）——stage1 是整表
      // replaceAll 语义，批边界成对照片会漏配；全表粗筛留给扫后全局管线
      // 恰好一次（dedup1 段）。此处若有代表行拷贝（旧 stage1 残留），只
      // 过滤本批 ids，绝不重算/覆写 dedup_merge 表。
      final skipMap = snap?.skipMap ?? db.dedupMerge.loadSkipMap();

      // 2026-10-31 三班 done 判据：本地档=已装班齐（visual_vec ∧ ocr_meta ∧ photo 域 face_meta）
      // 云档=ocr_meta 主判据（历史契约，勿动）
      final faceIds = snap?.faceIds ?? db.faceDao.faceMetaIds();
      final doneSet = snap?.doneSet ?? enrichDoneSetFor(
        db: db,
        metas: metas,
        mode: mode,
        localOcrInstalled: _localOcrInstalled,
        localFaceInstalled: _localFaceInstalled,
      );

      // 云档分支需要 ocr_meta done 集合（用于判断是否写 OCR 元数据）
      final ocrDone = mode == ActiveMode.cloud
          ? db.ocrMeta.donePhotoIds()
          : <String>{};

      final todo = enrichTodoFor(metas: metas, doneSet: doneSet);
      if (todo.isEmpty) {
        if (bailIfCancelled()) return [];
        debugPrint('[album-enrich] noop（无新增）');
        // 空态不写进度（doneBase=0）；直接构造避免吞掉上一轮快照。
        ctx.state = const EnrichState(phase: EnrichPhase.done);
        return [];
      }
      final capped = limit != null ? todo.take(limit).toList() : todo;
      debugPrint(
          '[album-enrich] photos=${metas.length} todo=${todo.length}（limit=${capped.length}）');

      // dedup skip 成员不调 API（skipMap 已在 metas 装载处一次读取；
      // 批级不重算 stage1，整表仍由扫后全表 dedup1 段补一次）。
      final reps = [
        for (final m in capped)
          if (!skipMap.containsKey(m.id)) m,
      ];
      final nSkip = capped.length - reps.length;
      debugPrint(
          '[album-enrich] API=${reps.length} 复制=$nSkip（dedup 成员不调）');

      final initialDoneIds = doneSet;
      final snapshot = enrichProgressSnapshot(
          totalAll: metas.length, todoLength: todo.length);
      debugPrint('[album-enrich] progress base=${snapshot.doneBase}/${snapshot.totalAll}');
      ctx.state = ctx.state.copyWith(
        total: reps.length,
        doneBase: snapshot.doneBase,
        totalAll: snapshot.totalAll,
        stageStartedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

      // 进度分子 = 本轮 todo 在 DB 里新移出的照片数（2026-11-08 首开
      // 修复 D2/R1）：每次写点逐张问库，与启动快照/终态校准同一 per-mode
      // 判据；成功事件计数无法区分 partial 泳道缺行、补扫重试同一张和
      // dedup 成员拷贝，会虚报 100%（复审 BLOCKER）。逐张问库天然单调
      // （落行只增不减），同一张重试不重数；启动前已完成者归 doneBase，
      // 不重复计入。failedShared 每轮清空；返回链 (成功数, failed,
      // lanePartial) 与补扫门控语义一字不动。
      final failedShared = <String>{};
      final t0 = DateTime.now();
      // 单轮扫描（2026-10-17 从 worker 抽出，主扫/补扫复用）：list=本轮
      // 待扫照片；trackDone 只用于保留调用方/返回链既有语义。返回
      // (成功数, 失败 id, ocr 泳道 partial id, 429 限流张数)（T15）。
      Future<(int, List<String>, List<String>, int)> sweepRound(
          List<PhotoMeta> list, bool trackDone) async {
        var cursor = 0;
        var okCount = 0; // A2 (2026-10-23): 批次完成计数，每 300 张触发 onBatchDone
        failedShared.clear();
        // 单一状态写点：成功/失败分支（含提前 continue/break）都调它，
        // 本地档 continue 不再跳过进度写点（勘误 §2）。分子按 DB 真值
        // 逐张重数，天然单调、同一张重试不会重复计数。
        void publishProgress() {
          // 本轮 todo 里新增落行的照片数（逐张按 DB 真值，天然去重）。
          // ponytail: 每张重读 done 集（O(n) 查询/张），若大库进度刷新
          // 成瓶颈就换成落行时增量维护的完成集合。
          final doneSet = enrichDoneSetFor(
            db: db,
            metas: capped,
            mode: mode,
            localOcrInstalled: _localOcrInstalled,
            localFaceInstalled: _localFaceInstalled,
          );
          final doneNow = capped
              .where((m) => !initialDoneIds.contains(m.id) && doneSet.contains(m.id))
              .length;
          // #327：failed 展示单调不回跳——补扫轮 failedShared.clear() 会把
          // 展示值瞬间打回 0（同轮 UI 在 30↔0 抖动）；取 max 保单调，终态
          // 仍由返回的 failed 列表按真实剩余失败数校准。
          final shown = failedShared.length > ctx.state.failed
              ? failedShared.length
              : ctx.state.failed;
          ctx.state = ctx.state.copyWith(
            done: doneNow.clamp(0, ctx.state.totalAll),
            failed: shown,
          );
        }
        // A 曲线 enrich 期 Native Heap 595,601 KB：32MiB 全局在途字节预算
        // 包住「上传字节 + 响应对象」的整段生命周期，try/finally 覆盖
        // continue / 5 连败 break / catch 全部早退（§8.1 硬要求）。
        // 单图 >2MiB 已在 _uploadBytesFor 走 thumb 兜底；这里只封在途份数。
        Future<EnrichResult> budgetedEnrichOne(
            PhotoMeta m, Uint8List bytes, int w, int h) async {
          final cost = enrichCostBytes(bytes.length);
          final admitted = await uploadBudget.acquire(cost);
          if (!admitted) {
            throw StateError('单图字节超预算且无缩略图: ${m.id}');
          }
          try {
            // 测试模式：使用注入的 mock client（isolate 无法连接主 isolate 的 mock server）
            if (_debugClientInjected) {
              return await client!.enrichOne(
                photoId: m.id,
                sha256: m.sha256,
                uploadBytes: bytes,
                width: w,
                height: h,
              );
            }
            // 生产模式：HTTP 主 isolate 共享池 + parse 下放 Isolate.run
            final jsonStr = await client!.enrichOneRaw(
              photoId: m.id,
              sha256: m.sha256,
              uploadBytes: bytes,
              width: w,
              height: h,
            );
            return await parseEnrichResponseIsolated(jsonStr);
          } finally {
            uploadBudget.release(cost);
          }
        }
        // A1 OOM 回落闩：worker catch 命中可捕获 OOM 签名时置位一次；
        // ramp 尚未 spawn 的目标减半，已在飞 worker 不杀。per-run 不落盘。
        var oomLatched = false;
        Future<(int, List<String>, List<String>, int)> worker() async {
          final failed = <String>[];
          final lanePartial = <String>[];
          var localOk = 0;
          var localConnFail = 0; // T4: worker 本地连续失败计数
          var rateLimitedThisRound = 0; // T15: 429 限流计数（每 worker）

          // T24 三汇①（计划名 _applyEnrichResult；局部函数带下划线触发
          // no_leading_underscores_for_local_identifiers，去线同义）：
          // video/image 分支 fetch 分叉后共用的落表块单点化——落表序列
          // （ocr_meta+clearCarrier → ocr_full_vec → visual_vec →
          // photo_tag → face）与 ocr 泳道 partial 记账（lanePartial 写点）
          // 在此保序，两分支行为逐字节同。
          Future<void> applyEnrichResult(
              PhotoMeta m, EnrichResult result, Set<String> ocrDone) async {
            // 落四表（2026-09-23 恢复视觉泳道+tags 真值）：ocr_meta +
            // ocr_full_vec + visual_vec + photo_tag（enrich 落全量；tags
            // 阶段保留 donePhotoIds 幂等兜底）。
            // OCR 行（2026-09-18）：泳道失败（partial 含 ocr: 前缀）留白
            // 待重试；成功但无文本也落行——空行是「已跑过」的主标记
            //（否则该照片永远入 todo，每轮管线重上传）。
            final ocrOk = !result.partial.any((p) => p.startsWith('ocr:'));
            if (!ocrOk) lanePartial.add(m.id);
            // face 班失败（partial 含 face: 前缀）→ 整张不置 done（下轮重跑三班）
            // 但 OCR/vis 结果照常应用（视觉向量/tags 仍落库）。
            final faceOk = !result.partial.any((p) => p.startsWith('face:'));
            // T12 事务包裹（仿 media_scanner._upsertAll idiom）：四表落库
            // 原子化——中途抛错（SQLITE_FULL 等）整段回滚，杜绝 ocr_meta
            // 已落而向量/tags 缺失 → computeEnrichTodo 只认 ocr_meta 行
            // → 半提交照片永久漏重跑。BEGIN..COMMIT 段纯同步无 await，
            // 单 isolate 内并发 worker 的 BEGIN 不可能穿插进事务窗口。
            db.db.execute('BEGIN');
            try {
              if (ocrOk && faceOk && (!ocrDone.contains(m.id) || result.ocrText.isNotEmpty)) {
                db.ocrMeta.upsert(OcrRow(
                  photoId: m.id,
                  text: result.ocrText,
                  density: result.density,
                  nBlocks: result.nBlocks,
                  status: 'done',
                  source: 'enrich_fc',
                ));
                // OCR 真跑重写 → 随附清载体判定（2026-09-26 SO 载体分流
                // spec §5 增量语义：text 变化才重判，下轮 carrier 阶段补）。
                // enrich_fc_copy 拷贝路径不清——拷贝源图已判；hard 路由
                // 被清也零成本（物理路由下轮免费重判）。
                db.photoMeta.clearCarrier(m.id);
              }
              if (result.ocrVec != null) {
                db.ocrFullVec.upsert(m.id, result.ocrVec!);
              }
              if (result.visualVec != null &&
                  !result.partial.any((p) => p.startsWith('vis:'))) {
                db.visualVec.upsert(m.id, result.visualVec!);
              }
              if (result.tags.isNotEmpty &&
                  result.mainTag != null &&
                  !result.partial.any((p) => p.startsWith('vis:'))) {
                final sub = <String>[];
                final sc = <double>[];
                for (final t in result.tags.take(5)) {
                  // #288（响应形状护栏）：畸形内元素跳过不抛——在 BEGIN 事务
                  // 内抛 TypeError 会整段回滚四表=整张失败+每轮重传同一批
                  // 字节。与 photo_tag_dao headContentTag 的畸形容忍同款。
                  if (t.length < 2 || t[0] is! String || t[1] is! num) continue;
                  sub.add(t[0] as String);
                  sc.add((t[1] as num).toDouble());
                }
                db.photoTag.upsert(PhotoTagRow(
                  photoId: m.id,
                  mainTag: result.mainTag!,
                  subTags: sub,
                  scores: sc,
                  rawTags: result.tags,
                  quality: 0.0, // enrich 无 meta_photo 质量分（同 legacy 口径）
                ));
              }
              db.db.execute('COMMIT');
            } catch (_) {
              db.db.execute('ROLLBACK');
              rethrow;
            }
            // face 消费在事务外：_ingestFacesFor 含 await（目录解析平台
            // 通道等），事务跨 await 会被并发 worker 的 BEGIN 穿插报
            // 「transaction within a transaction」；face 失败自有 catch
            // 自愈语义（下轮 todo 重跑），不参与上面的四表半提交问题。
            // 人脸消费（2026-10-20 Task 3b）：enrich 响应 faces → face_service.ingestFaces
            // bbox 已由 mapFacesToOriginalSpace 映射到原图空间；
            // face 班失败（faceOk=false）→ 不写 face_meta（下轮 todo 自动重跑）。
            if (faceOk && result.faces.isNotEmpty) {
              try {
                await _ingestFacesFor(db, m.id,
                    EnrichClient.mapFacesToOriginalSpace(
                        result.faces, m.width, m.height),
                    m.width, m.height);
              } catch (e) {
                // 人脸摄入抛错（face: 泳道失败，同 ocr: 口径）→ 计入
                // lanePartial 驱动本轮补扫重跑；不加则 ocr 行已落、照片
                // 出 todo 而 face_meta 无行=人脸结果永久缺失。
                if (kDebugMode) debugPrint('[album-enrich] face ingest fail ${m.id}: $e');
                lanePartial.add(m.id);
              }
            } else if (faceOk && result.faces.isEmpty) {
              // 空 faces 也写 face_meta done（n_faces=0）——标记该照片已处理
              db.faceDao.upsertMeta(
                  FaceMetaRow(photoId: m.id, status: 'done', nFaces: 0));
            }
            // modality 仲裁已上移至管线公共尾部（recomputeModalityAll，
            // 此时 tag/向量已就绪，信号完整）；此处不再仲裁（2026-09-19）。
            // A2 (2026-10-23): 每 300 张成功触发增量重建。
            localOk++;
            okCount++;
            publishProgress();
            localConnFail = 0; // T4: 成功后重置本地计数
            if (okCount % 300 == 0) {
              onBatchDone?.call();
            }
          }

          while (true) {
            final i = cursor++;
            if (i >= list.length) break;
            // 取消钩子（张边界轮询，沿扫描取消批 idiom）：主扫/补扫同经
            // 此循环一律生效；在途张完成落库后停，已提交行不动。
            if (ctx.state.cancelRequested) break;
            final m = list[i];
            try {
              // A1 测试缝：首张处理时抛一次模拟本机堆 OOM（走下方 catch
              // 的白名单判据），验证 ramp latch；生产恒 false。
              if (_debugThrowOomOnce) {
                _debugThrowOomOnce = false;
                throw FlutterError('Out of memory');
              }
              // FIX 1: 本地档分派（在视频/图片分支前）
              if (mode == ActiveMode.local) {
                // 解析输入路径
                final String path;
                if (m.kind == 'video') {
                  final t = m.thumbPath;
                  if (t == null || !File(t).existsSync()) {
                    failed.add(m.id);
                    failedShared.add(m.id);
                    publishProgress();
                    continue;
                  }
                  path = t;
                } else {
                  final entity = await AssetEntity.fromId(m.id);
                  if (entity == null) {
                    failed.add(m.id);
                    failedShared.add(m.id);
                    publishProgress();
                    continue;
                  }
                  final file = await entity.file;
                  if (file == null || !file.existsSync()) {
                    failed.add(m.id);
                    failedShared.add(m.id);
                    publishProgress();
                    continue;
                  }
                  path = file.path;
                }

                // 本地 runner 单泳道调用
                final r = await _localRunner!.enrichOne(
                  photoId: m.id,
                  imagePath: path,
                  width: m.width,
                  height: m.height,
                );

                // Task 2 (2026-10-31): 本地档人脸班（视觉班完成后跑）
                // 仅照片类（m.kind != 'video'）+ 人脸班未禁用 + 有客户端 + face_meta 不存在
                if (m.kind != 'video' &&
                    _localFaceClient != null &&
                    !faceIds.contains(m.id)) {
                  try {
                    final fr = await _localFaceClient!.processPhoto(path);
                    if (fr.faces.isNotEmpty) {
                      final enrichFaces = photoFacesToEnrichFaces(fr);
                      await _ingestFacesFor(db, m.id, enrichFaces, m.width,
                          m.height,
                          client: _localFaceClient!.ortClient!);
                    } else {
                      // 无脸→写 meta done/nFaces=0（与云档 faceOk && faces.isEmpty 同语义）
                      db.faceDao.upsertMeta(
                          FaceMetaRow(photoId: m.id, status: 'done', nFaces: 0));
                    }
                  } catch (e) {
                    // 人脸班失败不拖累视觉班（vis 表已落）
                    if (kDebugMode) debugPrint('[album-enrich] local face fail ${m.id}: $e');
                    // face 表无行→reface/pipeline 重跑自愈（与云档 faceOk=false 同语义）
                  }
                }

                // 簿记（沿云档 idiom：partial 含 vis: 前缀 → lanePartial）
                if (r.partial.isEmpty) {
                  localOk++;
                  okCount++;
                  publishProgress();
                  if (okCount % 300 == 0) {
                    onBatchDone?.call();
                  }
                } else {
                  lanePartial.add(m.id);
                }
                continue;
              }

              // D2 (2026-10-26): kind='video' 的行不查 AssetEntity、不碰 mp4 原文件
              if (m.kind == 'video') {
                final t = m.thumbPath;
                if (t == null || !File(t).existsSync()) {
                  failed.add(m.id);
                  failedShared.add(m.id);
                  publishProgress();
                  continue;
                }
                // 首帧 jpg（keyframe，≤ 数百 KB）直传，走与图片一致的压缩/上传通道
                final up = await _uploadBytesFor(File(t), m);
                final result = await budgetedEnrichOne(m, up.$1, up.$2, up.$3);
                await applyEnrichResult(m, result, ocrDone);
                continue;
              }
              // 读原图 bytes（AssetEntity.file 取绝对路径）
              final entity = await AssetEntity.fromId(m.id);
              if (entity == null) {
                failed.add(m.id);
                failedShared.add(m.id);
                publishProgress();
                continue;
              }
              final file = await entity.file;
              if (file == null || !file.existsSync()) {
                failed.add(m.id);
                failedShared.add(m.id);
                publishProgress();
                continue;
              }
              // 上传中图（2026-09-17 OOM/吞吐终修）：原图 2-14MB ×并发上传
              // 在 dart:io 内部缓冲堆积（慢上联下 16→64MB growable 扩容指纹）
              // 撑爆 ~115MB Dart 堆（真机 127 张后全灭），且单张上传 14s+。
              // 压到长边 1280（P0 fc_ocr 既定口径：「原图或 ≥1280 中图」，
              // 小字质量已验证）→ ~300KB/张；压缩失败（HEIC 等）回退
              // 512 thumb（本地 paddle 兜底原图识别）。
              final up = await _uploadBytesFor(file, m);
              final result = await budgetedEnrichOne(m, up.$1, up.$2, up.$3);
              await applyEnrichResult(m, result, ocrDone);
            } on SocketException catch (e) {
              localConnFail++; // T4: 本地计数递增
              if (kDebugMode) debugPrint('[album-enrich] conn fail $m.id: $e');
              failed.add(m.id);
              failedShared.add(m.id);
              publishProgress();
              if (localConnFail >= 5) {
                debugPrint('[album-enrich] 5 连续连接失败，整批切 legacy');
                break;
              }
            } catch (e) {
              if (isCatchableOom(e) && !oomLatched) {
                oomLatched = true; // A1: 本轮一次性回落闩
                debugPrint('[album-enrich] 可捕获 OOM 签名，ramp 目标减半（已在飞不杀）');
              }
              if (e is EnrichHttpException && e.isRateLimited) {
                rateLimitedThisRound++; // T15: 429 与普通失败分开计数
                // 限流窗内不许全速连打（网络镜 F2，2026-11-10）：此前 429
                // 只计数就 continue，48 worker 对剩余 todo 零退避地连打，
                // 每发都完整上传 ~300KB 再吃 429——既放大服务端压力也把
                // 本轮 todo 烧成 failed。按服务端 Retry-After（缺省 2s）
                // 在该 worker 内让一拍；补扫轮的门控（rateLimited>0 跳过）
                // 与本退避同源，都是 AGENTS 429-abort 原则的落点。
                // #98/#100（取消间隙）：Retry-After（HTTP-date 差值）服务端
                // 可控且无上界——原样睡会把取消请求的生效窗吞到分钟级。
                // 钳到 30s 硬上界；睡醒后循环顶自会轮询 cancelRequested。
                final backoff = e.retryAfter ?? const Duration(seconds: 2);
                await Future<void>.delayed(
                    backoff > _kMax429Backoff ? _kMax429Backoff : backoff);
              }
              if (kDebugMode) debugPrint('[album-enrich] ERR ${m.id}: $e');
              failed.add(m.id);
              failedShared.add(m.id);
              publishProgress();
            }
            if (cursor % 25 == 0) {
              final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
              debugPrint('[album-enrich] progress $cursor/${list.length} '
                  'failed=${failedShared.length} '
                  '(${(cursor / secs).toStringAsFixed(1)}/s)');
            }
          // 单轮返回链保留 (localOk, failed, lanePartial) 既有语义；
          // ctx.state.done/failed 只供展示，不参与补扫门控。
          }
          return (localOk, failed, lanePartial, rateLimitedThisRound);
        }
        // FIX 1: 本地档用 kLocalEnrichConcurrency + 温度节流；云档用 ramp spawn
        final workers =
            <Future<(int, List<String>, List<String>, int)>>[];
        if (mode == ActiveMode.local) {
          // 本地档：简单并发（温度节流）
          final maxConcurrency =
              ThermalMonitor.instance.concurrencyLimit(kLocalEnrichConcurrency);
          for (var i = 0; i < maxConcurrency && i < list.length; i++) {
            workers.add(worker());
          }
        } else {
          // 云档：ramp spawn（A3 2026-10-23）
          var spawned = 0;
          final ramp = _debugRamp;
          // A1: 用户定档 48 对齐——batch/全轮同 target，无 12 路残留。
          // 首扫流式恒 48 槽（runStreamBatch）；此 ramp 只用于非流式单批。
          // 不提「在飞 48」：32MiB 字节闸控内存，提并发只换来服务端排队。
          final spawnTarget = ramp?.target ?? AppConfig.enrichConcurrency;
          var effectiveTarget = oomLatched ? (spawnTarget / 2).round().clamp(1, spawnTarget) : spawnTarget;
          final step = ramp?.step ?? AppConfig.enrichRampStep;
          final interval = ramp?.interval ??
              Duration(seconds: AppConfig.enrichRampIntervalSec);

          // Spawn first batch immediately.
          // 批级常驻 worker 恒饱和：首波直接拉满 target（无 15s ramp），
          // 否则每批首页都要等 5×15s 才到 12 worker，违背「秒级可用」。
          final firstBatch = batch ? effectiveTarget : (ramp?.start ?? AppConfig.enrichRampStart);
          for (var i = 0; i < firstBatch && spawned < effectiveTarget; i++) {
            workers.add(worker());
            spawned++;
          }

          // Spawn remaining in batches with delays.
          while (spawned < effectiveTarget) {
            // 取消后停生成（已生成 worker 在循环顶自停，不再空等 ramp 间隔）。
            if (ctx.state.cancelRequested) break;
            await Future.delayed(interval);
            // #98：间隔内来的取消不再生成下一批（旧实现只在 delay 前查，
            // 取消落在 15s 间隔内仍会放出 step 个新 worker）。
            if (ctx.state.cancelRequested) break;
            // A1 latch: 命中可捕获 OOM 签名后，尚未 spawn 的目标一次性减半。
            if (oomLatched) {
              effectiveTarget = (spawnTarget / 2).round().clamp(1, spawnTarget);
              debugPrint('[album-enrich] OOM latch: ramp target $spawnTarget→$effectiveTarget');
            }
            final batchEnd = (spawned + step).clamp(0, effectiveTarget);
            for (var i = spawned; i < batchEnd; i++) {
              workers.add(worker());
            }
            spawned = batchEnd;
          }
        }

        if (lastSpawnedWorkers == 0) lastSpawnedWorkers = workers.length;
        final results = await Future.wait(workers);
        final rateLimitedSum =
            results.fold<int>(0, (a, r) => a + r.$4);
        if (rateLimitedSum > 0) {
          debugPrint('[album-enrich] 本轮 429 限流 $rateLimitedSum 张，跳过补扫');
        }
        return (
          results.fold<int>(0, (a, r) => a + r.$1),
          results.expand((r) => r.$2).toList(),
          results.expand((r) => r.$3).toList(),
          rateLimitedSum,
        );
      }

      var (roundOk, failed, lanePartial, rateLimitedCount) =
          await sweepRound(reps, true);
      if (lanePartial.isNotEmpty) {
        debugPrint('[album-enrich] ocr 泳道 partial：${lanePartial.length} 张（计入补扫）');
      }

      // FIX 1: 本地档不补扫（无网络瞬态故障）；云档走瞬态窗补扫（2026-10-17）
      if (mode == ActiveMode.cloud) {
        var resweep = 0;
        while (resweep < 2 &&
            !ctx.state.cancelRequested &&
            enrichShouldResweep(
                lastRoundOk: roundOk,
                failedCount: failed.length,
                lanePartialCount: lanePartial.length,
                rateLimitedCount: rateLimitedCount)) {
          resweep++;
          final reids = {...failed, ...lanePartial};
          debugPrint('[album-enrich] resweep round $resweep: ${reids.length} 张');
          final byId = {for (final m in reps) m.id: m};
          (roundOk, failed, lanePartial, rateLimitedCount) = await sweepRound(
              [for (final id in reids) byId[id]!], false);
          debugPrint('[album-enrich] resweep round $resweep done: '
              '剩 failed=${failed.length} 泳道partial=${lanePartial.length}');
        }
      }

      // dedup 成员拷贝代表行（dedup skip 语义；2026-09-28 抽为函数+缺啥补啥）。
      // 2026-11-01 B5：拆 cloud-only 闸——本地库 dedup_merge 实有成员行
      // （87ee537 的「本地无 dedup 概念」前提已被证伪），skip 过滤本就
      // 不分模式，拷贝必须同语义跟上，否则成员永久 todo。
      if (!batch) applyDedupMemberCopies(db, capped, skipMap);

      // 终态 DB 校准（D2/R1）：运行中为本轮新增完成数（provider 加
      // doneBase）、终态按 totalAll − remaining 校准为库内绝对完成数；
      // 运行中/终态/重启三处共用同一 per-mode 判据，不再用成功事件计数
      // 做下界（partial 缺行与补扫重数会虚报 100%）。新照片运行中入库 →
      // 分母钉在启动快照，终态按同判据校准，重启按 DB 重派生即对齐。
      final metasNow = batch ? metas : db.photoMeta.listAll();
      final remaining = enrichTodoFor(
        metas: metasNow,
        doneSet: enrichDoneSetFor(
          db: db,
          metas: metasNow,
          mode: mode,
          localOcrInstalled: _localOcrInstalled,
          localFaceInstalled: _localFaceInstalled,
        ),
      ).length;
      // 终态切换到库内绝对完成数（供 T3b provider 显示）；下界 =
      // DB 派生的运行中新增完成数（真单调计数，不再是成功事件计数），
      // 上界防越界。运行中分子与终态分子不同尺度，二者由同一 DB 判据
      // 派生，且运行中分子全程单调。
      final low = ctx.state.done > ctx.state.totalAll ? ctx.state.totalAll : ctx.state.done;
      final calibratedDone =
          (ctx.state.totalAll - remaining).clamp(low, ctx.state.totalAll);
      // 取消=正常终态（非 error）：旗标随终态快照复位不残留（沿
      // IngestController settle idiom），不阻塞下轮；已提交行不动，
      // 剩余照片照旧留 todo 下轮自愈。
      final cancelled = ctx.state.cancelRequested;
      ctx.state = ctx.state.copyWith(
        phase: EnrichPhase.done,
        done: calibratedDone,
        failed: failed.length,
        cancelled: cancelled,
        cancelRequested: false,
      );
      if (cancelled) {
        debugPrint('[album-enrich] 已取消：本轮剩余 $remaining 张留待下轮');
      }
      debugPrint('[album-enrich] progress base=${ctx.state.doneBase}/${ctx.state.totalAll} '
          'final=${ctx.state.done} done=${reps.length} failed=${failed.length} '
          '泳道partial=${lanePartial.length}');
      return failed;
    } catch (e) {
      ctx.state = ctx.state.copyWith(
          phase: EnrichPhase.error,
          error: e.toString(),
          cancelRequested: false);
      if (kDebugMode) debugPrint('[album-enrich] error: $e');
      rethrow;
    }
  }
}

/// A1: 可捕获的 OOM 类错误签名白名单。真正的系统级 OOM 直接杀进程、
/// 无 Dart 异常可拦截——这里只认本机堆 OOM 等浮为异常的窄签名，不承诺
/// 防系统级 OOM。（enrich batch target 48 的回落闩只靠这些签名触发。）
bool isCatchableOom(Object e) {
  final s = e.toString().toLowerCase();
  return s.contains('outofmemoryerror') ||
      s.contains('out of memory') ||
      (s.contains('malloc') && s.contains('failed'));
}

/// dedup 成员资产拷贝（2026-09-23 恢复全量落库；2026-09-28 缺啥补啥护栏）。
/// 成员缺什么资产才拷代表什么资产——成员自己付过成本的向量/tags 不被静默
/// 覆盖（恢复路径缺口：旧实现无条件 upsert visual_vec/photo_tag）。OCR 行
/// 拷贝留 source='enrich_fc_copy' 痕（不清 carrier，拷贝源图已判）。
void applyDedupMemberCopies(
    AppDatabase db, Iterable<PhotoMeta> members, Map<String, String> skipMap) {
  for (final m in members) {
    final repId = skipMap[m.id];
    if (repId == null) continue;
    final repOcr = db.ocrMeta.get(repId);
    if (repOcr != null && db.ocrMeta.get(m.id) == null) {
      db.ocrMeta.upsert(OcrRow(
        photoId: m.id,
        text: repOcr.text,
        density: repOcr.density,
        nBlocks: repOcr.nBlocks,
        status: repOcr.status,
        source: 'enrich_fc_copy',
      ));
    }
    final repOcrFull = db.ocrFullVec.load(repId);
    if (repOcrFull != null && db.ocrFullVec.load(m.id) == null) {
      db.ocrFullVec.upsert(m.id, repOcrFull);
    }
    final repVis = db.visualVec.get(repId);
    if (repVis != null && db.visualVec.get(m.id) == null) {
      db.visualVec.upsert(m.id, repVis);
    }
    final repTag = db.photoTag.get(repId);
    if (repTag != null && db.photoTag.get(m.id) == null) {
      db.photoTag.upsert(PhotoTagRow(
        photoId: m.id,
        mainTag: repTag.mainTag,
        subTags: repTag.subTags,
        scores: repTag.scores,
        rawTags: repTag.rawTags,
        quality: repTag.quality,
      ));
    }
  }
}

final enrichControllerProvider =
    NotifierProvider<EnrichController, EnrichState>(
  EnrichController.new,
);
