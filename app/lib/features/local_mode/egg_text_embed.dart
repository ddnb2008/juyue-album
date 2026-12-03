import 'dart:math' as math;
import 'dart:typed_data';

import 'ort_client.dart';
import 'tokenizer/hf_tokenizer.dart';

/// EmbeddingGemma text tower: encode text → 768-dim L2-normalized vector.
///
/// Model inputs (runtime names, never hardcoded):
/// - input_ids: int64 [batch, seq]
/// - attention_mask: int64 [batch, seq]
/// - image_features: float32 [n, 512] (empty for text-only: shape [0, 512])
/// - video_features: float32 [n, 512] (empty: shape [0, 512])
/// - audio_features: float32 [n, 512] (empty: shape [0, 512])
///
/// Output: sentence_embedding float32 [768] (already L2-normalized by model).
class EggTextEmbed {
  EggTextEmbed(this._ortClient, this._tokenizer);

  final OrtClient _ortClient;
  final HfTokenizer _tokenizer;

  /// Embed text → 768-dim vector (L2-normalized).
  Future<Float32List> embed(String text) async {
    if (text.isEmpty) {
      return Float32List(768); // zero-vector guard
    }

    final tokenIds = _tokenizer.encode(text);
    final seqLen = tokenIds.length;

    // Build feeds: input_ids + attention_mask + three empty feature slots
    final inputIds = Int64List.fromList(tokenIds);
    final attentionMask = Int64List.fromList(List.filled(seqLen, 1));

    // Empty feature slots: shape [0, 512] for text-only path
    final emptyFeatures = Float32List(0);

    final feeds = <String, dynamic>{
      'input_ids': {'data': inputIds, 'shape': [1, seqLen], 'dtype': 'int64'},
      'attention_mask': {'data': attentionMask, 'shape': [1, seqLen], 'dtype': 'int64'},
      'image_features': {'data': emptyFeatures, 'shape': [0, 512]},
      'video_features': {'data': emptyFeatures, 'shape': [0, 512]},
      'audio_features': {'data': emptyFeatures, 'shape': [0, 512]},
    };

    // Name-based: matches Kotlin embedBitmap:115 + main.dart:873;
    // fetching only the needed output avoids materializing seq×vocab last_hidden_state.
    final outputs = await _ortClient.run(feeds, outputNames: const ['sentence_embedding']);
    final rawVec = outputs['sentence_embedding'] as Float32List;

    assert(rawVec.length == 768,
        'egg text embed dim=768, got ${rawVec.length}');

    // L2 normalize (idempotent if model already normalized, harmless)
    return _l2Normalize(rawVec);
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
