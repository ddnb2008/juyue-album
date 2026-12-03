import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// EmbeddingGemma vision tower: encode image → 768-dim L2-normalized vector.
///
/// Pipeline (Kotlin side, one channel call):
/// 1. Decode bitmap
/// 2. ImagePreprocess.toTensor → pixel_values [1, n_patches, 768]
/// 3. Construct pixel_position_ids [1, n_patches, 2]
/// 4. Run vision encoder → image_features [n_patches, 512]
/// 5. Run text model with image_features + empty text → sentence_embedding [768]
///
/// Dart side is a thin shell: pass image path, receive 768-dim vector.
class EggVisionEmbed {
  EggVisionEmbed({
    required this.visionModelPath,
    required this.textModelPath,
  });

  final String visionModelPath;
  final String textModelPath;

  static const MethodChannel _ch =
      MethodChannel('flutter_paddle_ocr/ort_generic');

  /// Embed image → 768-dim vector (L2-normalized).
  Future<Float32List> embed(String imagePath) async {
    if (imagePath.isEmpty) {
      throw ArgumentError('imagePath cannot be empty');
    }

    final result = await _ch.invokeMethod<List<Object?>>('eggVisionEmbed', {
      'imagePath': imagePath,
      'visionModelPath': visionModelPath,
      'textModelPath': textModelPath,
    });

    if (result == null) {
      throw StateError('eggVisionEmbed returned null');
    }

    final vec = Float32List.fromList(
        [for (final e in result) (e as num).toDouble()]);

    assert(vec.length == 768,
        'egg vision embed dim=768, got ${vec.length}');

    // L2 normalize (idempotent if model already normalized, harmless)
    return _l2Normalize(vec);
  }

  static Float32List _l2Normalize(Float32List v) {
    var sumSq = 0.0;
    for (final x in v) {
      sumSq += x * x;
    }
    final norm = math.sqrt(sumSq);
    if (norm < 1e-12) {
      return Float32List.fromList(List.filled(v.length, 0.0));
    }
    return Float32List.fromList(v.map((x) => x / norm).toList());
  }
}
