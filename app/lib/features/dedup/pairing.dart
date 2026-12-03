// ponytail: 精确 O(n²) 配对；n 超过 2 万的墙见计划候选 H2（LSH / 增量）。
/// 查重配对共享助手（助手内部性能批 P2，2026-11-30）：M5 删除级扫描
/// （`scanDedup`）与 B9 省调用级 stage2（`stage2Merge`）共用。
///
/// 手法：哈希 / 向量物化成连续数组，去掉逐对 String 键 Map 查找；点积走
/// `Float32x4` 四车道乘加。精确算法——海明逐对相同；余弦与标量（float64
/// 累加）差 ≤ 1e-7：四车道 float32 部分和每 32 车道并入 float64 总和，
/// 长链 float32 舍入误差不累积，只剩乘积本身的 float32 舍入。
library;

import 'dart:typed_data';

import '../../core/utils/math_ext.dart' show hammingDistance;

// ponytail: 整字哈希 2.6k×1152 ≈ 10 MB 约几十毫秒，相对省下的全量配对可忽略；
// 内容变化但向量字节不变（如元数据）不该触发重算。
/// 向量内容指纹（FNV-1a 64，16 位十六进制）：id 仅决定遍历顺序，不进输出。
/// 同 id 覆盖向量（重 enrich）字节变了就会变，行数与 created_at 看不出这一点。
String vecWordsFingerprint(Map<String, Float32List> corpus) {
  const int offset = -5182984613904434083;
  const int prime = 1099511628211;
  var h = offset;
  final ids = corpus.keys.toList()..sort();
  for (final id in ids) {
    final v = corpus[id]!;
    final words = Uint32List.view(v.buffer, v.offsetInBytes, v.length);
    for (final w in words) {
      h ^= w;
      h *= prime;
    }
  }
  return h.toUnsigned(64).toRadixString(16).padLeft(16, '0');
}


/// 海明距离 ≤ [maxDist] 的全部 (i, j)（i < j），按 (i, j) 升序。
List<(int, int)> hammingPairs(Int64List h, int maxDist) {
  final n = h.length;
  final out = <(int, int)>[];
  for (var i = 0; i < n; i++) {
    final a = h[i];
    for (var j = i + 1; j < n; j++) {
      if (hammingDistance(a, h[j]) <= maxDist) out.add((i, j));
    }
  }
  return out;
}

/// 余弦 ≥ [minCos] 的全部 (i, j, cos)（i < j），按 (i, j) 升序。
/// 输入须已归一化（归一化沿用调用方）。长度不同的对恒不比（#209 混合
/// 维度口径：不产出，等价于 cos=0）；长度非 4 倍数的尾段走标量。
List<(int, int, double)> cosPairs(List<Float32List> unit, double minCos) {
  final n = unit.length;
  final lanes = List<Float32x4List?>.filled(n, null);
  for (var i = 0; i < n; i++) {
    lanes[i] = _lanesOf(unit[i]);
  }
  final out = <(int, int, double)>[];
  for (var i = 0; i < n; i++) {
    final a = unit[i];
    final la = lanes[i];
    for (var j = i + 1; j < n; j++) {
      final b = unit[j];
      if (a.length != b.length) continue;
      final lb = lanes[j];
      final s = la != null && lb != null ? _dot4(la, lb, a, b) : _dot(a, b);
      if (s >= minCos) out.add((i, j, s));
    }
  }
  return out;
}

/// 每个向量一次性建四车道视图：起始 16 字节对齐才 view，否则复制到新分配
/// 缓冲（VM 分配实践中对齐）；仍不对齐 → null，该向量全程走标量。
Float32x4List? _lanesOf(Float32List v) {
  final lanes = v.length ~/ 4;
  if (lanes == 0) return null;
  if (v.offsetInBytes % 16 == 0) {
    return Float32x4List.view(v.buffer, v.offsetInBytes, lanes);
  }
  final copy = Float32List.fromList(v);
  if (copy.offsetInBytes % 16 != 0) return null;
  return Float32x4List.view(copy.buffer, copy.offsetInBytes, lanes);
}

double _dot(Float32List a, Float32List b) {
  var s = 0.0;
  for (var k = 0; k < a.length; k++) {
    s += a[k] * b[k];
  }
  return s;
}

/// 四车道乘加；每 32 车道把部分和并入 float64 总和，尾段标量。
double _dot4(Float32x4List a, Float32x4List b, Float32List ta, Float32List tb) {
  var total = 0.0;
  var acc = Float32x4.zero();
  var k = 0;
  while (k < a.length) {
    final end = k + 32 < a.length ? k + 32 : a.length;
    for (; k < end; k++) {
      acc += a[k] * b[k];
    }
    total += acc.x + acc.y + acc.z + acc.w;
    acc = Float32x4.zero();
  }
  for (var t = a.length * 4; t < ta.length; t++) {
    total += ta[t] * tb[t];
  }
  return total;
}
