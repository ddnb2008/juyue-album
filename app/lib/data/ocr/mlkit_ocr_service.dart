/// 端侧 OCR fallback（S4a 轨 B）：ML Kit 中文识别（bundled 模型）。
///
/// - 无 GMS 依赖（bundled plain library，LineageOS 13 可用——装机冒烟验证）。
/// - 2026-09-13 起降级为 fallback：主力是 PaddleOcrNativeService（PP-OCRv6
///   票据/招牌召回显著更强——同库 hasText 57% vs P0 71%）。
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import 'ocr_service.dart';
export 'ocr_service.dart' show OcrResult;

class MlKitOcrService implements OcrService {
  final TextRecognizer _recognizer = TextRecognizer(
    script: TextRecognitionScript.chinese,
  );

  /// 识别单图。[image] 优先原图（P0 口径：PP-OCRv6 吃原图；512 缩略图
  /// 会丢小字——实测 MLKit-on-thumb 漏 139/547 张的小场景文字）。
  @override
  Future<OcrResult> recognize(File image,
      {required int width, required int height, int maxSideLen = 960}) async {
    final longEdge = math.max(width, height);
    final shortEdge = math.min(width, height);
    if (shortEdge > 0 && longEdge / shortEdge > 4.0) {
      return const OcrResult(
          text: '', density: 0, nBlocks: 0, status: 'pending_long_image');
    }
    try {
      final vision = InputImage.fromFile(image);
      final res = await _recognizer.processImage(vision);
      final blocks = res.blocks;
      final text = blocks.map((b) => b.text).join('\n');
      var area = 0.0;
      for (final b in blocks) {
        area += quadAreaOf([
          for (final p in b.cornerPoints) [p.x.toDouble(), p.y.toDouble()],
        ]);
      }
      final imgArea = (width * height).toDouble();
      final density = imgArea > 0 ? (area / imgArea).clamp(0.0, 1.0) : 0.0;
      return OcrResult(
        text: text,
        density: density,
        nBlocks: blocks.length,
        status: 'done',
        source: 'mlkit',
      );
    } catch (_) {
      return const OcrResult(
          text: '', density: 0, nBlocks: 0, status: 'failed');
    }
  }

  @override
  void close() => _recognizer.close();
}