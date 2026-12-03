import 'dart:typed_data';
import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/cluster_service.dart';

void main() {
  group('P1-11: 增量质心滑动后成员 dist 重算', () {
    // 辅助：构造归一化向量
    Float32List vec(List<double> vals) {
      final v = Float32List(512);
      var n = 0.0;
      for (var i = 0; i < vals.length && i < 512; i++) {
        v[i] = vals[i];
        n += vals[i] * vals[i];
      }
      n = math.sqrt(n);
      if (n > 0) {
        for (var i = 0; i < vals.length && i < 512; i++) {
          v[i] /= n;
        }
      }
      return v;
    }

    test('assignIncremental 质心变化显著时重算新并入成员 dist', () {
      // 构造：旧质心 [0.8,0.6,0,...]，新照片 [0.6,0.8,0,...]
      // 原 cos = 0.96 >= 0.45 会并入；滑动后质心 ≈ [0.707,0.707,...]
      // 新成员对新质心的 cos ≈ 0.99（需重算而非返回原 0.96）
      final oldCent = vec([0.8, 0.6]); // 归一化后 [0.8,0.6,...]
      final newVec = vec([0.6, 0.8]); // 归一化后 [0.6,0.8,...]

      // 调用真实 assignIncremental
      final res = assignIncremental(
        photoIds: ['p1'],
        vectors: [newVec],
        centroids: [oldCent],
        centroidSizes: [1],
        threshold: 0.45,
      );

      expect(res.length, 1);
      expect(res[0].photoId, 'p1');
      expect(res[0].createdNew, isFalse); // 并入旧簇

      // 验证：返回的 dist 应与新质心（约 [0.707,0.707]）的 cos 一致
      // 新质心 = (oldCent + newVec) / 2 归一化后 ≈ [0.707, 0.707, ...]
      // 新成员对新质心的 cos ≈ 0.99
      expect(res[0].dist, closeTo(0.99, 0.02));
    });
  });
}