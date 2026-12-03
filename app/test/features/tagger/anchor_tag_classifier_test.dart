/// 本地锚分类器测试（2026-09-19 tongyi 空间改名迁移）：
/// 合成 8×dim 锚，构造对齐类 k 的向量，classify 应选 k。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/features/tagger/anchor_tag_classifier.dart';

Float32List _anchors(int pick, int other) {
  final dim = AppConfig.embeddingDim;
  final v = Float32List(8 * dim);
  for (var i = 0; i < 8; i++) {
    for (var k = 0; k < dim; k++) {
      v[i * dim + k] = i * 0.1 + k * 0.01 + (i == pick ? 1.0 : 0.0);
    }
  }
  return v;
}

void main() {
  test('classify 选中与该向量同向的锚（打乱偏置）', () {
    final clf = AnchorTagClassifier.debug(_anchors(3, 7));
    final dim = AppConfig.embeddingDim;
    final v = Float32List(dim);
    for (var k = 0; k < dim; k++) {
      v[k] = 3 * 0.1 + k * 0.01 + 1.0;
    }
    expect(clf.classify(v), 3);
  });

  test('未归一化输入内部归一（同向不同长结果一致）', () {
    final clf = AnchorTagClassifier.debug(_anchors(5, 0));
    final dim = AppConfig.embeddingDim;
    final v = Float32List(dim);
    for (var k = 0; k < dim; k++) {
      v[k] = (5 * 0.1 + k * 0.01 + 1.0) * 37.0;
    }
    expect(clf.classify(v), 5);
  });
}
