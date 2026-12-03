/// S4a OCR 控制器（2026-09-13 三引擎重构）：未软删照片逐张识别，落 ocr_meta。
///
/// 引擎链：paddle native（主力，PP-OCRv6 small）→ 失败 fallback ML Kit；
/// 疑难池（meanScore<0.6 或 0 文本）在 [ocrCloudRetry] 开启时送百度云端
/// PP-OCRv6 复读（每日 2 万页免费额度）。
/// 断点续跑：status∈{done,imported} 跳过。
/// 输入优先缩略图（512；原图仅在无缩略图时兜底）；云端疑难池只传缩略图，且本地档不出网。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;

import '../../core/config/app_config.dart';
import '../../core/db/ocr_meta_dao.dart';
import '../../data/ocr/baidu_cloud_ocr_service.dart';
import '../../data/ocr/mlkit_ocr_service.dart';
import '../../data/ocr/ocr_mode.dart';
import '../../data/ocr/ocr_service.dart';
import '../../data/ocr/ocr_perf.dart';
import '../../data/ocr/paddle_ocr_native_service.dart';
import '../../domain/photo_meta.dart';
import '../local_mode/active_mode.dart';
import '../scan/ingest_controller.dart';

/// m4（安全批次 2）：OCR 出网计划——本地档（含读档失败）恒离线：引擎按离线档、
/// 疑难池不送云端；云端档照旧读用户偏好与配置。
({OcrMode mode, bool cloudRetry}) resolveOcrPlan(
        ActiveMode active, OcrMode pref, bool cloudRetryPref) =>
    active == ActiveMode.cloud
        ? (mode: pref, cloudRetry: cloudRetryPref)
        : (mode: OcrMode.offline, cloudRetry: false);

enum OcrPhase { idle, running, done, error }

class OcrState {
  const OcrState({
    this.phase = OcrPhase.idle,
    this.done = 0,
    this.total = 0,
  });

  final OcrPhase phase;
  final int done;
  final int total;

  OcrState copyWith({
    OcrPhase? phase,
    int? done,
    int? total,
  }) =>
      OcrState(
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
      );
}

class OcrController extends Notifier<OcrState> {
  OcrService? _primary;
  MlKitOcrService? _fallback;
  BaiduCloudOcrService? _cloud;
  /// online 模式的本地回落引擎（云端失败/断网时兜底）。
  OcrService? _localFallback;

  @override
  OcrState build() => const OcrState();

  Future<void> start({int? limit}) async {
    if (state.phase == OcrPhase.running) return;
    state = const OcrState(phase: OcrPhase.running);
    debugPrint('[album-ocr] start engine=${AppConfig.ocrEngine}');
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final metas = db.photoMeta.listAll();
      final doneIds = db.ocrMeta.donePhotoIds();

      // OCR 输入优先原图（P0 口径；缩略图丢小字）。photo_meta.path 是
      // relativePath 非文件系统路径，须走 AssetEntity.file 取绝对路径。
      final limited = (limit != null
              ? metas
                  .where((m) => !doneIds.contains(m.id) && m.thumbPath != null)
                  .take(limit)
              : metas.where((m) => !doneIds.contains(m.id) && m.thumbPath != null))
          .toList();

      // B9 stage2 事前合并（P0 ocr_full.py 消费 dedup_stage2.json 同构）：
      // skip 成员不调引擎，代表识别完成后拷 OcrRow。
      final skipMap = db.dedupMerge.loadSkipMap();
      final capped = [
        for (final m in limited)
          if (!skipMap.containsKey(m.id)) m,
      ];
      debugPrint('[album-ocr] photos=${metas.length} ocrDone=${doneIds.length} '
          'todo=${limited.length}（识别${capped.length} '
          '复制${limited.length - capped.length}）');

      // 引擎选择（2026-09-11 在线/离线可选）：
      // offline = paddle native（自适应池）+ ML Kit fallback；
      // online = PP-OCRv6 云主引擎，单张失败回落本地 paddle。
      final plan = resolveOcrPlan(await ActiveModePrefs.current(),
          await OcrModeStore.load(), AppConfig.ocrCloudRetry);
      debugPrint('[album-ocr] mode=${plan.mode}');
      if (plan.mode == OcrMode.online) {
        _primary ??= BaiduCloudOcrService();
        _localFallback ??= await () async {
          final saved = await OcrPerf.load();
          if (saved != null) {
            return PaddleOcrNativeService(
                poolSize: saved.pool, threadsPerEngine: saved.threads);
          }
          return PaddleOcrNativeService(); // 云模式回落：默认档，不 autotune
        }();
      } else if (AppConfig.ocrEngine == 'paddle') {
        // 设备自适应（2026-09-11）：优先用持久化配置（自动基准测试或
        // 手动档）；未测过时先 autotune（样本=待识别前 6 张缩略图，
        // ~30-60s 一次性，结果持久化后续零开销）。
        _primary ??= await () async {
          final saved = await OcrPerf.load();
          if (saved != null) {
            return PaddleOcrNativeService(
                poolSize: saved.pool, threadsPerEngine: saved.threads);
          }
          // 分层采样：按像素面积排序取小/中/大各 2 张。
          final byArea = [...capped]..sort((a, b) =>
              (a.width * a.height).compareTo(b.width * b.height));
          final picks = <PhotoMeta>[
            ...byArea.take(2),
            ...byArea.skip(byArea.length ~/ 2).take(2),
            ...byArea.skip(2).take(2),
          ];
          final samples = <File>[
            for (final pm in picks)
              if (pm.thumbPath != null) File(pm.thumbPath!),
          ];
          if (samples.isEmpty) return PaddleOcrNativeService();
          debugPrint('[album-ocr] 首次 autotune（样本 ${samples.length} 张）…');
          final best = await OcrPerf.autotune(samples);
          return PaddleOcrNativeService(
              poolSize: best.pool, threadsPerEngine: best.threads);
        }();
      }
      final cloudEnabled = plan.cloudRetry;

      var done = 0;
      var hasText = db.ocrMeta.countHasText();
      var failed = db.ocrMeta.count(status: 'failed');
      var cloudRetried = 0;
      // 批量框架保留；池=1 实例（夜测回退）时批=1 即串行，
      // 未来池调回并发只需改 _poolSize + batchN 两处。
      const batchN = AppConfig.ocrBatchN;
      for (var s = 0; s < capped.length; s += batchN) {
        final batch = capped.sublist(
            s, (s + batchN).clamp(0, capped.length));
        final results = await Future.wait(
          [for (final m in batch) _processOne(m, cloudEnabled)],
          eagerError: false,
        );
        for (final r in results) {
          if (r.hasText) hasText++;
          if (r.status == 'failed') failed++;
          if (r.source == 'baidu_cloud') cloudRetried++;
          done++;
        }
        state = state.copyWith(done: done, total: capped.length);
        debugPrint(
            '[album-ocr] progress $done/${capped.length} hasText=$hasText cloud=$cloudRetried');
        // P1（2026-09-11）：批间让渲染帧插队（事件循环让步）。
        await Future<void>.delayed(Duration.zero);
      }

      // dedup skip 成员拷代表 OCR 行（source 标 dedup_copy 供对账）。
      final doneRows = {
        for (final r in db.ocrMeta.listHasText()) r.photoId: r,
      };
      var copied = 0;
      for (final e in skipMap.entries) {
        final member = e.key, keep = e.value;
        final keepRow = doneRows[keep];
        if (keepRow == null) continue;
        if (db.ocrMeta.donePhotoIds().contains(member)) continue;
        db.ocrMeta.upsert(OcrRow(
          photoId: member,
          text: keepRow.text,
          density: keepRow.density,
          nBlocks: keepRow.nBlocks,
          status: 'done',
          source: 'dedup_copy',
        ));
        copied++;
      }
      debugPrint('[album-ocr] dedup 复制 $copied 张 OCR 行(来自代表)');

      state = state.copyWith(
          phase: OcrPhase.done, done: done, total: capped.length);
      debugPrint('[album-ocr] done total=${limited.length} hasText=$hasText '
          'pending=${db.ocrMeta.count(status: 'pending_long_image')} '
          'failed=$failed cloud=$cloudRetried');
    } catch (e) {
      state = state.copyWith(phase: OcrPhase.error);
      debugPrint('[album-ocr] error $e');
    }
  }

  /// 单张全链处理：原图优先 → paddle（池并发）→ ML Kit fallback →
  /// 可选云端疑难池 → 落库。返回最终 OcrResult（计数由调用方聚合）。
  Future<OcrResult> _processOne(PhotoMeta m, bool cloudEnabled) async {
    final db = await ref.read(appDatabaseProvider.future);
    // 缩略图优先（2026-09-11 吞吐优化）：det/rec 输入上限 960px，12MP 原图
    // 先解成 48MB ARGB 再缩到 960 是纯浪费（BitmapFactory+OpenCV 预处理
    // 是并发下的真瓶颈）；缩略图 decode 快 10-20x，精度几乎无损
    //（云端疑难池同口径也是只传缩略图）。
    File input = File(m.thumbPath!);
    if (!await input.exists()) {
      try {
        final entity = await AssetEntity.fromId(m.id);
        final origin = await entity?.file;
        if (origin != null && await origin.exists()) input = origin;
      } catch (_) {/* 无缩略图无原图：recognize 自身会 failed */}
    }
    var r = await _primary!.recognize(input, width: m.width, height: m.height, maxSideLen: 768);
    // online 模式回落（2026-09-11）：云端单张失败（429/断网/超时）→
    // 本地 paddle 补跑，断网不停摆。
    if (r.status == 'failed' && _localFallback != null) {
      final rLocal = await _localFallback!
          .recognize(input, width: m.width, height: m.height, maxSideLen: 768);
      if (rLocal.status == 'done') r = rLocal;
    }
    // 两遍法（2026-09-11）：768 快扫后，低置信（rec 猜字信号）或高密度
    // （细小文字多）照片用原图 960 精识——题卷/文档小字在缩略图+768 下会花
    //（实测过秦论被读乱），二遍把质量拉回；原图结果更好才采纳。
    // P3（2026-09-11）：长截图（宽高比≥2.5）跳过二遍——density 判据
    // 对它们恒真（天然高密度），但 768 结果已够好；原图 960 二遍在长图上
    // 推理量暴增（det 输入 ∝ 面积），实测拖慢全量 3-8 分钟纯浪费。
    final isLongImage =
        (m.height / m.width) >= 2.5 || (m.width / m.height) >= 2.5;
    if (input.path == m.thumbPath &&
        !isLongImage &&
        r.source == 'paddle_native' && // 云端已是 960 全分辨率，无需二遍
        (r.meanScore < 0.85 || r.density > 0.08) &&
        r.status == 'done') {
      try {
        final entity = await AssetEntity.fromId(m.id);
        final origin = await entity?.file;
        if (origin != null && await origin.exists()) {
          final r2 = await _primary!.recognize(
              origin, width: m.width, height: m.height, maxSideLen: 960);
          if (r2.status == 'done' &&
              (r2.meanScore > r.meanScore || r2.nBlocks > r.nBlocks)) {
            r = r2;
          }
        }
      } catch (_) {/* 原图不可达：保留快扫结果 */}
    }
    // 主引擎 failed → ML Kit fallback（paddle 模型加载失败等）。
    if (r.status == 'failed' && AppConfig.ocrEngine == 'paddle') {
      _fallback ??= MlKitOcrService();
      r = await _fallback!.recognize(input, width: m.width, height: m.height);
    }
    // 疑难池（默认关）：本地低置信/0 文本 → 云端 PP-OCRv6 复读，
    // 只传缩略图（隐私线）。云端失败保留本地结果。
    if (r.status == 'failed') {
      debugPrint('[ocr] 照片 ${m.id} 本地引擎失败: ${r.text}');
    }
    if (cloudEnabled && r.needsCloudRetry && m.thumbPath != null) {
      _cloud ??= BaiduCloudOcrService();
      final cr = await _cloud!.recognize(
        File(m.thumbPath!),
        width: m.width,
        height: m.height,
      );
      if (cr.status == 'done') r = cr;
    }
    if (r.status == 'failed') {
      debugPrint('[ocr] 照片 ${m.id} OCR 最终失败: ${r.text}');
    }
    db.ocrMeta.upsert(OcrRow(
      photoId: m.id,
      text: r.text,
      density: r.density,
      nBlocks: r.nBlocks,
      status: r.status,
      source: r.source,
    ));
    return r;
  }
}

final ocrControllerProvider =
    NotifierProvider<OcrController, OcrState>(OcrController.new);