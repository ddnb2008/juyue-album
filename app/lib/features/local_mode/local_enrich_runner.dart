/// 本地视觉班 enrich runner（路线 2 裁决 2026-10-30）。
///
/// 单泳道：EggVisionEmbed.embed(path) → 768 向量 →
///   ① VocabReadout.readout(vec, vocab, vmat) top-15 标签
///   ② argmax(eggAnchors @ vec) mainTag 0-7
/// 一次向量派生，enrich 链零 LLM 调用。
///
/// 失败态：embed 异常 → partial=['vis:embed']，不抛异常（下轮自愈）。
/// 落库：photo_tag + visual_vec（双表）。
library;

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';

import '../../core/db/ocr_full_vec_dao.dart';
import '../../core/db/ocr_meta_dao.dart';
import '../../core/db/photo_tag_dao.dart';
import '../../core/db/vec_store.dart';
import '../../data/model_store/model_integrity.dart';
import '../../data/model_store/model_manifest.dart';
import '../../data/ocr/ocr_service.dart';
import 'active_mode.dart';
import 'egg_vision_embed.dart';
import 'local_model_paths.dart';
import 'vocab_assets.dart';
import 'vocab_readout.dart';

/// 本地 enrich 并发度（S3 定标回填，2026-11-01 实测）。
/// 2：app 2.8G/6G guest、宿主 RSS 饱和 8.5G（10G 容器限内）。
/// 3：≈4.3G guest，6 vCPU 饱和（2 worker=377% CPU，每 worker ~1.9 核）。
/// 4 会逼近 guest 6G 顶（低内存杀手风险），如升需先扩 AVD ramSize。
const int kLocalEnrichConcurrency = 3;

/// 温度状态枚举（对齐 Android PowerManager.ThermalStatus）。
enum ThermalStatus { normal, warm, hot, emergency }

/// 温度监听器（单例，Kotlin 侧推状态→Dart 消费）。
class ThermalMonitor {
  ThermalMonitor._();
  static final ThermalMonitor instance = ThermalMonitor._();

  ThermalStatus _status = ThermalStatus.normal;
  MethodChannel? _channel;

  /// 当前温度状态。
  ThermalStatus get status => _status;

  /// 初始化 method channel 监听（应用启动时调用一次）。
  void initChannel() {
    if (_channel != null) return;
    _channel = const MethodChannel('album/thermal');
    _channel!.setMethodCallHandler((call) async {
      if (call.method == 'thermalStatusChanged') {
        final statusName = call.arguments as String?;
        final status = _parseStatus(statusName);
        updateStatus(status);
      }
    });
  }

  /// 更新温度状态（Kotlin method channel 调用）。
  void updateStatus(ThermalStatus status) {
    if (_status == status) return;
    _status = status;
    debugPrint('[thermal] status=$status');
  }

  ThermalStatus _parseStatus(String? name) {
    switch (name) {
      case 'normal':
        return ThermalStatus.normal;
      case 'warm':
        return ThermalStatus.warm;
      case 'hot':
        return ThermalStatus.hot;
      case 'emergency':
        return ThermalStatus.emergency;
      default:
        return ThermalStatus.normal;
    }
  }

  /// 根据温度状态计算并发上限（WARM+ 减半，最低 1）。
  int concurrencyLimit(int baseConcurrency) {
    if (_status == ThermalStatus.normal) return baseConcurrency;
    if (_status == ThermalStatus.warm) {
      return (baseConcurrency / 2).ceil().clamp(1, baseConcurrency);
    }
    // hot/emergency → 最低 1
    return 1;
  }

  /// 测试注入。
  @visibleForTesting
  void debugSetStatus(ThermalStatus status) {
    _status = status;
  }

  /// 测试清理。
  @visibleForTesting
  void debugClear() {
    _status = ThermalStatus.normal;
  }
}

/// 本地视觉班 enrich 结果 DTO（自有，不复用云端 EnrichResult）。
class LocalEnrichResult {
  const LocalEnrichResult({
    this.rawTags = const [],
    this.mainTag,
    this.visualVec,
    this.ocrText,
    this.ocrVec,
    this.density = 0.0,
    this.nBlocks = 0,
    this.partial = const [],
  });

  /// [[tag, score], ...]，readout cos 作 score——形状与现役 raw_tags 全同。
  final List<List<dynamic>> rawTags;

  /// 0-7：egg 锚矩阵 @ visualVec argmax。
  final int? mainTag;

  /// 768 维（唯一模型产物，标签/mainTag 都从它派生）。
  final Float32List? visualVec;

  /// OCR 全文（null=OCR 未跑或无文字）。
  final String? ocrText;

  /// OCR 全文向量 768 维（null=OCR 未跑或 embed 失败）。
  final Float32List? ocrVec;

  /// OCR 文字密度（0-1）。
  final double density;

  /// OCR 文本块数。
  final int nBlocks;

  /// 'vis:embed' / 'ocr:recog' 失败态——沿现役约定。
  final List<String> partial;
}

/// 本地视觉班 runner（单泳道，输入=图片路径）。
///
/// 装配契约（#68，本地档专用）：[ocrService]/[textEmbedFn] 必须是本地实现
/// （PaddleOcrNativeService / EggTextEmbed）——本类不做模式校验，云 OCR/
/// 云嵌入通道严禁接入；egress 守卫在装配点 EnrichController 本地分支，
/// 换实现前先核对本地档 egress 红线。
class LocalEnrichRunner {
  LocalEnrichRunner({
    required this.embedder,
    required this.photoTagDao,
    required this.visualVecStore,
    this.ocrService,
    this.textEmbedFn,
    this.ocrMetaDao,
    this.ocrFullVecDao,
  });

  final EggVisionEmbed embedder;
  final PhotoTagDao photoTagDao;
  final VecStore visualVecStore;

  /// OCR 班依赖（可选）。null=纯视觉（现状）。
  final OcrService? ocrService;

  /// 文本嵌入函数（text → 768 向量）。null=不做 OCR 向量。
  final Future<Float32List> Function(String text)? textEmbedFn;

  final OcrMetaDao? ocrMetaDao;
  final OcrFullVecDao? ocrFullVecDao;

  static Float32List? _vocabMatrix;
  static List<String>? _vocab;
  static Float32List? _eggAnchors;

  /// m17（安全批次 2）：锚件消费前按清单 sha256 对账（同 vocab_assets 的矩阵闸）。
  /// 坏件在此抛错，三个静态保持 null，下次调用重试。
  static Future<void> verifyAnchorsIntegrity(File anchorFile) async {
    final asset =
        modelManifest.firstWhere((a) => a.fileName == 'egg_anchors.bin');
    if (!await ModelIntegrity.verifyFile(anchorFile, asset.sha256)) {
      throw StateError(
          '模型文件校验失败：egg_anchors.bin 内容与清单不一致，请在设置中重新下载');
    }
  }

  /// 懒加载词表+锚（进程内缓存）。从设备存储加载。
  static Future<void> _ensureAssets() async {
    if (_vocabMatrix != null && _vocab != null && _eggAnchors != null) return;

    final dir = await getApplicationSupportDirectory();
    final space = await ActiveModePrefs.space();
    final anchorFile = File('${dir.path}/models/${space.name}/egg_anchors.bin');

    if (!anchorFile.existsSync()) {
      requireLocalModelFiles(
          const ['egg_anchors.bin'], dirPath: dir.path, space: space.name);
    }
    await verifyAnchorsIntegrity(anchorFile);

    final results = await Future.wait([
      VocabAssets.loadVocabMatrix(),
      anchorFile.readAsBytes(),
    ]);

    final (vocab, matrix) = results[0] as (List<String>, Float32List);
    final anchorBytes = results[1] as Uint8List;

    // #42（缓存中毒）：先校验后落静态——畸形锚件在赋值前抛错，三个静态
    // 保持 null，下次调用重试加载；旧序「先赋值后校验」让坏件毒化进程级
    // 缓存（早退跳过校验，mainTag 永久算错或视觉班全灭，直到重启）。
    final anchors = Float32List.view(anchorBytes.buffer, anchorBytes.offsetInBytes,
        anchorBytes.lengthInBytes ~/ 4);
    if (anchors.length != 8 * 768) {
      throw StateError(
          'egg_anchors.bin shape mismatch: ${anchors.length} != 8*768');
    }

    _vocab = vocab;
    _vocabMatrix = matrix;
    _eggAnchors = anchors;
  }

  /// enrichOne(photoId, imagePath, width, height):
  ///   vec = await EggVisionEmbed.embed(path)
  ///   rawTags = VocabReadout.readout(vec, …) top-15
  ///   mainTag = argmax(eggAnchors @ vec)
  ///   embed 失败 -> partial=['vis:embed']，不抛异常
  ///   分段耗时日志：preproc_ms / vision_ms / decode_ms / embed_ms / ocr_ms / total_ms
  ///   班级幂等：visual_vec 已存在时跳过视觉班；ocr_meta 已存在时跳过 OCR 班
  Future<LocalEnrichResult> enrichOne({
    required String photoId,
    required String imagePath,
    int? width,
    int? height,
  }) async {
    final totalSw = Stopwatch()..start();
    String? ocrText;
    Float32List? ocrVec;
    double density = 0.0;
    int nBlocks = 0;
    final partial = <String>[];

    try {
      // 资产加载（preproc 阶段，含懒加载首次开销）。
      final preprocSw = Stopwatch()..start();
      await _ensureAssets();
      preprocSw.stop();

      // 视觉班幂等（#218）：按维度判——异维残留行（云 1152/损坏行）不算
      // 已完成，重跑本地班覆写自愈；旧「行存在即跳」让异维行永久毒化 done
      // 集（topK 按维过滤=静默语料损失）。
      final existingVec = visualVecStore.get(photoId);
      final hasVis = existingVec != null && existingVec.length == 768;
      Float32List? vec;
      List<List<dynamic>> rawTags = const [];
      int? mainTag;
      final decodeSw = Stopwatch();
      final embedSw = Stopwatch();

      // 唯一模型调用（vision embed = 前处理+推理+后处理）。
      final visionSw = Stopwatch()..start();
      if (!hasVis) {
        vec = await embedder.embed(imagePath);
        visionSw.stop();

        // 词表读出 + 锚 argmax（decode 阶段，纯 CPU）。
        decodeSw.start();
        final readout = VocabReadout.readout(
          vec,
          vocab: _vocab!,
          vocabMatrix: _vocabMatrix!,
          vocabDim: 768,
          topK: 15,
        );
        mainTag = _argmaxAnchors(vec, _eggAnchors!);
        decodeSw.stop();

        // 构造 rawTags + 落库（embed 阶段）。
        embedSw.start();
        rawTags = [
          for (final r in readout) [r.tag, r.cos],
        ];
        final subTags = readout.take(5).map((r) => r.tag).toList();
        final scores = readout.take(5).map((r) => r.cos).toList();

        photoTagDao.upsert(PhotoTagRow(
          photoId: photoId,
          mainTag: mainTag,
          subTags: subTags,
          scores: scores,
          rawTags: rawTags,
          quality: 0.0,
        ));
        visualVecStore.upsert(photoId, vec);
        embedSw.stop();
      } else {
        visionSw.stop();
      }

      // OCR 班（可选依赖）。
      final ocrSw = Stopwatch()..start();
      final ocrSvc = ocrService;
      final textEmbed = textEmbedFn;
      final metaDao = ocrMetaDao;
      final vecDao = ocrFullVecDao;
      // OCR 班幂等（#219）：按终态判——failed/pending_long_image 行照旧重试
      // （对齐 OcrMetaDao.donePhotoIds 的 status IN ('done','imported')）；
      // 旧「行存在即跳」让非终态行永久禁用 OCR 班（todo 永远清不掉）。
      final ocrRow = metaDao?.get(photoId);
      final hasOcrRow =
          ocrRow != null && (ocrRow.status == 'done' || ocrRow.status == 'imported');
      if (ocrSvc != null &&
          textEmbed != null &&
          metaDao != null &&
          vecDao != null &&
          !hasOcrRow) {
        // #289（零面积伪终端）：宽高未知（缺失/为 0）时不跑不落——0 当
        // 面积分母会把 density=0 的终态行落库，与真「无文字」不可分且行在
        // 即永久跳过。留 partial 信号，坏行留 todo 等维度补齐后自愈。
        if ((width ?? 0) <= 0 || (height ?? 0) <= 0) {
          partial.add('ocr:recog');
          debugPrint('[local-enrich] OCR skipped (width/height 未知，坏行留 todo)');
        } else {
          try {
            final ocrResult = await ocrSvc.recognize(
              File(imagePath),
              width: width!,
              height: height!,
              maxSideLen: 768,
            );

            // failed（缺模型等，recognize 不抛异常）→ 不落行不置文本：
            // 落 done 空行会把照片永久移出 todo（供料后无法自愈），这里
            // 保持 todo 待下轮重试，与 controller partial 门控同语义。
            if (ocrResult.status == 'failed') {
              partial.add('ocr:recog');
              debugPrint('[local-enrich] OCR failed (status=failed, no throw)');
            } else {
              ocrText = ocrResult.text;
              density = ocrResult.density;
              nBlocks = ocrResult.nBlocks;

              // #141（OCR 半提交）：先算文本向量、先落 ocr_full_vec，ocr_meta
              // done 行最后落——textEmbed 抛错/中途杀进程时 done 行未落，
              // 下轮按行缺位重跑 OCR 班自愈；旧序（行先向量后）会留下
              // done 行+缺向量=OCR 班永久跳过。无文本照片行为不变（只落
              // done 空行，主判据不认 ocr_full_vec）。
              if (ocrResult.hasText) {
                ocrVec = await textEmbed(ocrText);
                vecDao.upsert(photoId, ocrVec);
              }
              metaDao.upsert(OcrRow(
                photoId: photoId,
                text: ocrText,
                density: density,
                nBlocks: nBlocks,
                status: 'done',
                source: 'paddle_native',
              ));
            }
          } catch (e) {
            partial.add('ocr:recog');
            if (kDebugMode) debugPrint('[local-enrich] OCR failed: $e');
          }
        }
      }
      ocrSw.stop();

      totalSw.stop();

      final skipTokens = <String>[
        if (hasVis) 'vis=skip',
        if (hasOcrRow) 'ocr=skip',
      ];
      final skipStr = skipTokens.isEmpty ? '' : '${skipTokens.join(' ')} ';
      // #300：逐张日志含照片 id——release 下 debugPrint 不剥离，kDebugMode
      // 门控（debug 构建日志通道不受影响）。
      if (kDebugMode) {
        debugPrint(
            '[local-enrich] photo=$photoId '
            'preproc_ms=${preprocSw.elapsedMilliseconds} '
            'vision_ms=${visionSw.elapsedMilliseconds} '
            'decode_ms=${decodeSw.elapsedMilliseconds} '
            'embed_ms=${embedSw.elapsedMilliseconds} '
            'ocr_ms=${ocrSw.elapsedMilliseconds} '
            'total_ms=${totalSw.elapsedMilliseconds} '
            '$skipStr'
            'lanes=${partial.isEmpty ? 'ok' : 'partial'}');
      }

      return LocalEnrichResult(
        rawTags: rawTags,
        mainTag: mainTag,
        visualVec: vec,
        ocrText: ocrText,
        ocrVec: ocrVec,
        density: density,
        nBlocks: nBlocks,
        partial: partial,
      );
    } catch (e) {
      totalSw.stop();
      // #300：照片 id+异常原文不进 release logcat。
      if (kDebugMode) {
        debugPrint('[local-enrich] photo=$photoId '
            'preproc_ms=0 vision_ms=0 decode_ms=0 embed_ms=0 ocr_ms=0 '
            'total_ms=${totalSw.elapsedMilliseconds} '
            'lanes=partial error=$e');
      }
      return LocalEnrichResult(
        partial: const ['vis:embed'],
      );
    }
  }

  /// 8 锚点积 argmax（入参已 L2 归一，直接点积）。
  static int _argmaxAnchors(Float32List vec, Float32List anchors) {
    var best = -2.0;
    var bestIdx = 0;
    for (var c = 0; c < 8; c++) {
      var dot = 0.0;
      final off = c * 768;
      for (var k = 0; k < 768; k++) {
        dot += anchors[off + k] * vec[k];
      }
      if (dot > best) {
        best = dot;
        bestIdx = c;
      }
    }
    return bestIdx;
  }

  /// 测试注入（合成资产，跳过真实资产加载）。
  @visibleForTesting
  static void debugSetAssets(
    List<String> vocab,
    Float32List vocabMatrix,
    Float32List eggAnchors,
  ) {
    _vocab = vocab;
    _vocabMatrix = vocabMatrix;
    _eggAnchors = eggAnchors;
  }

  /// 测试清理。
  @visibleForTesting
  static void debugClearAssets() {
    _vocab = null;
    _vocabMatrix = null;
    _eggAnchors = null;
  }
}
