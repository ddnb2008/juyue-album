/// OCR 服务接口（2026-09-13 三引擎架构）。
///
/// - PaddleOcrNativeService：端侧 PP-OCRv6 small（主力，模型外供 `paddle_models/` 三件；
///   缺件时回退 MlKit）
/// - MlKitOcrService：ML Kit 中文（fallback；票据/小字召回弱于 PP-OCRv6：
///   同库 hasText 57% vs P0 71%）
/// - BaiduCloudOcrService：AI Studio PP-OCRv6 云端（疑难池可选，默认关；
///   每日 2 万页免费额度，异步 job 轮询 2-5s/张）
library;

import 'dart:io';

class OcrResult {
  const OcrResult({
    required this.text,
    required this.density,
    required this.nBlocks,
    required this.status,
    this.source = 'mlkit',
    this.meanScore = 0,
  });

  final String text;

  /// 文字密度（0-1）。P0 τ=0.045 口径（AppConfig.textDensityTau）。
  final double density;
  final int nBlocks;

  /// done | pending_long_image | failed。
  final String status;

  /// 产生引擎：paddle_native | mlkit | paddle_cloud。
  final String source;

  /// 行置信度均值（PP-OCRv6 rec_scores；ML Kit 无此值恒 0）。
  /// 疑难池判据：meanScore < 0.6 或 0 文本 → 送云端复读。
  final double meanScore;

  bool get hasText => text.trim().isNotEmpty && nBlocks > 0;

  /// 疑难判据（云端复读触发条件）。
  bool get needsCloudRetry => status == 'done' && (nBlocks == 0 || (meanScore > 0 && meanScore < 0.6));
}

abstract class OcrService {
  /// 识别单图。maxSideLen：det 输入上限（2026-09-11 快扫 768/精识 960
  /// 两档——推理量 ∝ 边长²，快扫 -36% 推理量；实现方忽略时按各自默认）。
  Future<OcrResult> recognize(File image,
      {required int width, required int height, int maxSideLen = 960});

  void close() {}
}

/// 四角点多边形鞋带公式面积（三引擎共用；PP-OCRv6 dt_polys / ML Kit
/// cornerPoints 同为四边形顶点序）。
double quadAreaOf(List<List<double>> pts) {
  if (pts.length < 4) return 0;
  var s = 0.0;
  for (var i = 0; i < pts.length; i++) {
    final a = pts[i];
    final b = pts[(i + 1) % pts.length];
    s += a[0] * b[1] - b[0] * a[1];
  }
  return s.abs() / 2;
}