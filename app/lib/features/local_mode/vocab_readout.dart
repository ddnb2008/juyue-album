/// 视觉向量→词表余弦读出纯函数（路线 2 裁决 2026-10-30）。
///
/// 与云端 TAG_MATRIX@v 同构的线性投影：visual_vec × vocab_matrix → top-15
/// 余弦标签，无 cos 地板（与云端 compute_tags 平价）。tie 按 vocab 索引升序
/// 稳定排序。cos 即落库 score（raw_tags [[tag,score]] 形状不变）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

class VocabReadout {
  VocabReadout._();

  /// [visualVec] × [vocabMatrix] → top-[topK] 余弦标签（降序，无地板）。
  ///
  /// [vocabMatrix] 行主序，行数 = [vocab].length，列数 = [vocabDim]。
  /// [visualVec] 长度必须 == [vocabDim]，否则 ArgumentError。
  /// [vocab] 空 → 空列表；[topK] > vocab.length → 全量返回。
  static List<({String tag, double cos})> readout(
    Float32List visualVec, {
    required List<String> vocab,
    required Float32List vocabMatrix,
    required int vocabDim,
    int topK = 15,
  }) {
    if (visualVec.length != vocabDim) {
      throw ArgumentError(
        'visualVec.length (${visualVec.length}) != vocabDim ($vocabDim)',
      );
    }
    if (vocab.isEmpty) return const [];

    // vec norm
    var vecNormSq = 0.0;
    for (var k = 0; k < vocabDim; k++) {
      vecNormSq += visualVec[k] * visualVec[k];
    }
    final vecInvNorm = vecNormSq > 0 ? 1.0 / math.sqrt(vecNormSq) : 0.0;

    final n = vocab.length;
    final cosines = List<double>.filled(n, 0.0);
    for (var i = 0; i < n; i++) {
      var dot = 0.0;
      var rowNormSq = 0.0;
      final off = i * vocabDim;
      for (var k = 0; k < vocabDim; k++) {
        final v = vocabMatrix[off + k];
        dot += v * visualVec[k];
        rowNormSq += v * v;
      }
      final rowInvNorm = rowNormSq > 0 ? 1.0 / math.sqrt(rowNormSq) : 0.0;
      cosines[i] = dot * vecInvNorm * rowInvNorm;
    }

    // indices sorted by cos desc, tie-break by vocab index asc
    final indices = List<int>.generate(n, (i) => i);
    indices.sort((a, b) {
      final cmp = cosines[b].compareTo(cosines[a]);
      return cmp != 0 ? cmp : a.compareTo(b);
    });

    final k = topK < n ? topK : n;
    final result = List<({String tag, double cos})>.generate(
      k,
      (i) => (tag: vocab[indices[i]], cos: cosines[indices[i]]),
    );
    return result;
  }
}
