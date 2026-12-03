// ignore_for_file: avoid_print
// T3 性能验证测试：剪枝路径 O(n²) 计数
// 验证热路径判定：100 成员簇，记录 _dot 与 _normalize 调用次数

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/cluster_service.dart'
    show pruneDriftedDomainClusters, testNormalizeCount, testDotCount;
import 'package:juyue_album/features/classify/domain_cluster.dart';

void main() {
  group('pruneDriftedDomainClusters performance', () {
    test('T3-verify: 100 成员簇计数基线', () {
      final dim = 100; // 100 维向量
      final memberCount = 100; // 100 成员簇

      // 构造 100 个随机向量（seeded）
      final rng = math.Random(42);
      final ids = List.generate(memberCount, (i) => 'p$i');
      final vectors = List.generate(
        memberCount,
        (_) => Float32List.fromList(
          List.generate(dim, (_) => rng.nextDouble()),
        ),
      );

      // 重置计数器（全局变量，在 cluster_service.dart 中定义）
      testNormalizeCount = 0;
      testDotCount = 0;

      // 构造单个 100 成员簇
      final clusters = [
        DomainCluster(
          clusterId: 'c0001',
          members: ids,
          centroid: Float32List(dim),
          repPhotoId: ids.first,
        ),
      ];

      // 执行剪枝（gate 设高，确保拆分发生）
      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: 0.99, // 极高 gate，确保大量拆分
        minSize: 6,
      );

      // 输出计数结果
      print('100 成员簇剪枝性能计数：');
      print('  _dot 调用次数: $testDotCount');
      print('  _normalize 调用次数: $testNormalizeCount');
      print('  拆分后簇数: ${pruned.length}');

      // 断言计数器被记录（验证测试本身有效）
      expect(testDotCount, greaterThan(0));
      expect(testNormalizeCount, greaterThan(0));

      // 热路径判定标准（计划定义）
      // 热路径 = _dot > 1000 或 _normalize > 500
      final isHotPath = testDotCount > 1000 || testNormalizeCount > 500;

      if (isHotPath) {
        print('✓ 确认为热路径（需优化）');
      } else {
        print('✗ 判定为冷路径（降级候选）');
      }
    });

    test('T3-opt: 预归一化优化断言——每个向量只归一化一次', () {
      final dim = 100;
      final memberCount = 20; // 20 成员簇，足够测试

      final rng = math.Random(12345);
      final ids = List.generate(memberCount, (i) => 'p$i');
      final vectors = List.generate(
        memberCount,
        (_) => Float32List.fromList(
          List.generate(dim, (_) => rng.nextDouble()),
        ),
      );

      // 重置计数器
      testNormalizeCount = 0;
      testDotCount = 0;

      final clusters = [
        DomainCluster(
          clusterId: 'c_test',
          members: ids,
          centroid: Float32List(dim),
          repPhotoId: ids.first,
        ),
      ];

      // 执行剪枝
      pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: 0.99,
        minSize: 6,
      );

      // 核心断言：预归一化后，_normalize 调用次数 = 成员数（每个向量一次）
      // ponytail: O(n²) 循环内不再重复归一化，计数从 O(n²) 降至 O(n)
      expect(testNormalizeCount, equals(memberCount),
          reason: '预归一化优化：每个向量只归一化一次，计数应等于成员数');
    });
  });
}