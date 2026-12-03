/// vec/face 测试向量 kit（T20 归一）。
///
/// unitAt/atCos 构造「2D 单位向量嵌入 dim 维」的 fixture 向量（其余维度
/// 填零，不影响归一化后的前两维），cosBetween 计算两向量余弦。
/// 消费方：cluster_prune_test / incremental_prune_test（原逐字拷贝的
/// unitVector2D/cosOf 三份收敛于此）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// 构造角 [angle]（弧度）的 2D 单位向量，嵌入 [dim] 维。
Float32List unitAt(double angle, {int dim = 768}) {
  final v = Float32List(dim);
  v[0] = math.cos(angle);
  v[1] = math.sin(angle);
  return v;
}

/// 构造与 x 轴夹角的余弦恰为 [cos] 的单位向量（= unitAt(acos(cos))）。
Float32List atCos(double cos, {int dim = 768}) =>
    unitAt(math.acos(cos), dim: dim);

/// 计算两向量余弦（先各自求范数再点积，与生产 _cos 口径同值）。
double cosBetween(Float32List a, Float32List b) {
  var n = 0.0;
  for (var i = 0; i < a.length; i++) {
    n += a[i] * a[i];
  }
  final na = math.sqrt(n);
  n = 0.0;
  for (var i = 0; i < b.length; i++) {
    n += b[i] * b[i];
  }
  final nb = math.sqrt(n);
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s / (na * nb);
}
