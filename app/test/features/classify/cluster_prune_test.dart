// NN-cos 质检门测试（批① T2，2026-11-03）
// 六件：链式拆分、良好簇零误伤、minSize 边界双测、幂等、全弱簇全解、gate 浮点边界

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/cluster_service.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';

import '../../helpers/vec_kit.dart';

/// 默认单簇构造（c0001 + 768 维零质心 + 首成员为代表）。
DomainCluster dc(List<String> ids) => DomainCluster(
      clusterId: 'c0001',
      members: ids,
      centroid: Float32List(768),
      repPhotoId: ids.first,
    );

void main() {
  group('pruneDriftedDomainClusters', () {
    // 从常量派生 gate 值（cluster_controller.dart）
    const visualGate = 0.88;
    const visualMinSize = 6;

    test('T2-1: 链式 fixture 拆分（几何构造离群成员）', () {
      // 构造：6 成员，其中 5 个紧密聚集，1 个远离
      // 紧密组：5 个小角度差向量（NN-cos > gate）
      // 离群者：大角度差，与所有成员 NN-cos < gate
      final angleCluster = 0.02; // 紧密组内间隔 ~1.15°
      final angleOutlier = math.pi / 3; // 离群者 60°

      final ids = ['p0', 'p1', 'p2', 'p3', 'p4', 'pOutlier'];
      final vectors = [
        unitAt(0.0),
        unitAt(angleCluster),
        unitAt(2 * angleCluster),
        unitAt(3 * angleCluster),
        unitAt(4 * angleCluster),
        unitAt(angleOutlier), // 离群
      ];

      // 验证：离群者与所有成员 cos < gate
      for (var i = 0; i < 5; i++) {
        expect(cosBetween(vectors[i], vectors[5]), lessThan(visualGate));
      }

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 预期：离群者被拆出，剩余 5 成员 < minSize 停止
      expect(pruned.length, equals(2));
      expect(pruned.any((c) => c.members.contains('pOutlier') && c.members.length == 1), isTrue);
      expect(pruned.any((c) => !c.members.contains('pOutlier') && c.members.length == 5), isTrue);
    });

    test('T2-2: 良好簇零误伤（全员 NN-cos≥gate）', () {
      // 构造 8 个角度接近的向量（cos 彼此 > gate）
      final angles = List.generate(8, (i) => i * 0.02); // 0°, 1.15°, 2.3°, ...
      final ids = angles.map((a) => 'p${a.toStringAsFixed(2)}').toList();
      final vectors = angles.map((a) => unitAt(a)).toList();

      // 验证所有成对 cos > gate
      for (var i = 0; i < vectors.length; i++) {
        for (var j = i + 1; j < vectors.length; j++) {
          expect(cosBetween(vectors[i], vectors[j]), greaterThan(visualGate));
        }
      }

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 预期：零拆分，原样返回
      expect(pruned.length, equals(1));
      expect(pruned.first.members.length, equals(ids.length));
    });

    test('T2-3a: minSize 边界 (size=minSize-1 不触碰)', () {
      // 构造 minSize-1=5 个成员，彼此 NN-cos < gate（本应拆但地板保护）
      final angles = List.generate(5, (i) => i * 0.5); // 大角度差
      final ids = angles.map((a) => 'p$a').toList();
      final vectors = angles.map((a) => unitAt(a)).toList();

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 预期：地板保护，不拆分
      expect(pruned.length, equals(1));
      expect(pruned.first.members.length, equals(5));
    });

    test('T2-3b: minSize 边界 (size=minSize 触发)', () {
      // 构造 minSize=6 个成员，包含一个离群点
      final angles = [0.0, 0.01, 0.02, 0.03, 0.04, 1.0]; // 最后一个离群
      final ids = angles.map((a) => 'p$a').toList();
      final vectors = angles.map((a) => unitAt(a)).toList();

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 预期：离群点被拆出
      expect(pruned.length, equals(2));
      expect(pruned.any((c) => c.members.length == 1 && c.members.contains('p1.0')), isTrue);
      expect(pruned.any((c) => c.members.length == 5), isTrue);
    });

    test('T2-4: 幂等（连跑两次第二次零改动）', () {
      final angles = [0.0, 0.02, 0.04, 0.06, 0.08, 1.0];
      final ids = angles.map((a) => 'p$a').toList();
      final vectors = angles.map((a) => unitAt(a)).toList();

      final clusters = [dc(ids)];

      final first = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 第二次以第一次输出为输入
      final second = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: first,
        gate: visualGate,
        minSize: visualMinSize,
      );

      // 预期：成员集完全一致
      final firstMembers = <String>{};
      for (final c in first) {
        firstMembers.addAll(c.members);
      }
      final secondMembers = <String>{};
      for (final c in second) {
        secondMembers.addAll(c.members);
      }
      expect(firstMembers, equals(secondMembers));
      expect(second.every((c) => c.members.isNotEmpty), isTrue);
    });

    test('T2-5: 全弱簇部分解（全员<gate，minSize 地板保护残留）', () {
      // 构造 7 个大角度差向量（彼此 cos < gate）
      final angles = List.generate(7, (i) => i * 0.6); // ~34° 间隔
      final ids = angles.map((a) => 'p$a').toList();
      final vectors = angles.map((a) => unitAt(a)).toList();

      // 验证所有成对 cos < gate
      for (var i = 0; i < vectors.length; i++) {
        for (var j = i + 1; j < vectors.length; j++) {
          expect(cosBetween(vectors[i], vectors[j]), lessThan(visualGate));
        }
      }

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: visualGate,
        minSize: visualMinSize, // =6
      );

      // 预期：minSize=6，循环剔除直到 size<6
      // 7→剔除1→6→再剔1→5（<6停止）
      // 结果：1个5成员残留簇 + 2个单张簇
      expect(pruned.length, equals(3));
      expect(pruned.where((c) => c.members.length == 1).length, equals(2));
      expect(pruned.any((c) => c.members.length == visualMinSize - 1), isTrue);
    });

    test('T2-6: gate 浮点边界（acos 构造 0.8799/0.8801 侧）', () {
      final gate = 0.88;

      // 构造恰好高于 gate 的角度
      final angleAbove = math.acos(gate + 0.0001); // cos 恰 > gate

      // 构造两组：组内 cos 刚达标，组间不达标
      final ids = <String>[];
      final vectors = <Float32List>[];

      // 组 1：6 个接近的向量（cos > gate）
      for (var i = 0; i < 6; i++) {
        ids.add('p1_$i');
        vectors.add(unitAt(i * angleAbove));
      }

      // 组 2：1 个远离的向量（与组 1 的 NN-cos < gate）
      ids.add('p2_0');
      vectors.add(unitAt(6 * angleAbove + math.pi / 3));

      final clusters = [dc(ids)];

      final pruned = pruneDriftedDomainClusters(
        ids: ids,
        vectors: vectors,
        clusters: clusters,
        gate: gate,
        minSize: visualMinSize,
      );

      // 预期：组 2 成员被拆出
      expect(pruned.length, greaterThan(1));
      expect(pruned.any((c) => c.members.contains('p2_0') && c.members.length == 1), isTrue);

      // 被剔成员新簇断言：clusterId 占位符 '__pruned__'
      final outlier = pruned.firstWhere((c) => c.members.contains('p2_0'));
      expect(outlier.clusterId, equals('__pruned__'));
      expect(outlier.repPhotoId, equals('p2_0'));
    });

    test('T5: screen domain prune fixture (15 photos -> 7 clusters)', () {
      final dim = 768;
      // 构造 screen 域 fixture（Option A）：
      // 2 个簇：每簇 5 张有效成员 + 1 张漂移成员 = 12 张
      // 3 个单例 = 3 张
      // 总计：15 张照片

      // 簇 1：6 个成员（5 好 + 1 漂移）
      final angles1 = <double>[
        0.0, 0.02, 0.04, 0.06, 0.08, // 5 个紧密成员（NN-cos > gate）
        math.pi / 3, // 漂移成员（60°，与所有成员 NN-cos < gate）
      ];
      final ids1 = ['s_c0001_p0', 's_c0001_p1', 's_c0001_p2', 's_c0001_p3', 's_c0001_p4', 's_c0001_drift'];
      final vectors1 = angles1.map((a) => unitAt(a)).toList();

      // 簇 2：6 个成员（5 好 + 1 漂移）
      final angles2 = <double>[
        math.pi + 0.0, math.pi + 0.02, math.pi + 0.04, math.pi + 0.06, math.pi + 0.08, // 5 个紧密成员
        math.pi + math.pi / 3, // 漂移成员
      ];
      final ids2 = ['s_c0002_p0', 's_c0002_p1', 's_c0002_p2', 's_c0002_p3', 's_c0002_p4', 's_c0002_drift'];
      final vectors2 = angles2.map((a) => unitAt(a)).toList();

      // 3 个单例
      final ids3 = ['s_singleton1', 's_singleton2', 's_singleton3'];
      final vectors3 = [
        unitAt(math.pi / 4),
        unitAt(math.pi / 2),
        unitAt(3 * math.pi / 4),
      ];

      // 合并所有
      final allIds = [...ids1, ...ids2, ...ids3];
      final allVectors = [...vectors1, ...vectors2, ...vectors3];

      final clusters = [
        DomainCluster(
          clusterId: 'c0001',
          members: ids1,
          centroid: Float32List(dim),
          repPhotoId: ids1.first,
        ),
        DomainCluster(
          clusterId: 'c0002',
          members: ids2,
          centroid: Float32List(dim),
          repPhotoId: ids2.first,
        ),
        // 单例各成独立簇
        DomainCluster(
          clusterId: 'singleton1',
          members: [ids3[0]],
          centroid: Float32List(dim),
          repPhotoId: ids3[0],
        ),
        DomainCluster(
          clusterId: 'singleton2',
          members: [ids3[1]],
          centroid: Float32List(dim),
          repPhotoId: ids3[1],
        ),
        DomainCluster(
          clusterId: 'singleton3',
          members: [ids3[2]],
          centroid: Float32List(dim),
          repPhotoId: ids3[2],
        ),
      ];

      final pruned = pruneDriftedDomainClusters(
        ids: allIds,
        vectors: allVectors,
        clusters: clusters,
        gate: visualGate, // 0.88
        minSize: visualMinSize, // 6
      );

      // 预期：7 个簇
      // - 2 个 5 张簇（原两簇各剔除漂移成员后）
      // - 5 个单张簇（2 个漂移成员 + 3 个原单例）
      expect(pruned.length, equals(7));

      // 验证两个 5 张簇存在
      final fiveMemberClusters = pruned.where((c) => c.members.length == 5).toList();
      expect(fiveMemberClusters.length, equals(2));

      // 验证五个单张簇存在
      final singletonClusters = pruned.where((c) => c.members.length == 1).toList();
      expect(singletonClusters.length, equals(5));

      // 验证漂移成员被拆出
      expect(
        pruned.any((c) => c.members.contains('s_c0001_drift') && c.members.length == 1),
        isTrue,
      );
      expect(
        pruned.any((c) => c.members.contains('s_c0002_drift') && c.members.length == 1),
        isTrue,
      );

      // 验证原单例仍在
      for (final singletonId in ids3) {
        expect(
          pruned.any((c) => c.members.contains(singletonId)),
          isTrue,
        );
      }
    });

    test('T7: wave4 多簇 prune 等价性（idToIdx 提升后行为零变化）', () {
      // 构造：3 个簇
      // - c1: 6 成员（5 好 + 1 漂移），>= minSize，应 prune
      // - c2: 7 成员（6 好 + 1 漂移），>= minSize，应 prune
      // - c3: 4 成员（全好），< minSize，不触碰
      // 验证：输出顺序 = c1 残留 + c1 漂移单张 + c2 残留 + c2 漂移单张 + c3 原样

      final dim = 768;
      final gate = 0.88;
      final minSize = 6;

      // c1: 5 紧密 + 1 漂移
      final c1Angles = [0.0, 0.02, 0.04, 0.06, 0.08, math.pi / 3];
      final c1Ids = ['c1_p0', 'c1_p1', 'c1_p2', 'c1_p3', 'c1_p4', 'c1_drift'];
      final c1Vecs = c1Angles.map((a) => unitAt(a)).toList();

      // c2: 6 紧密 + 1 漂移
      final c2Angles = [
        math.pi, math.pi + 0.02, math.pi + 0.04, math.pi + 0.06, math.pi + 0.08, math.pi + 0.10,
        math.pi + math.pi / 3,
      ];
      final c2Ids = ['c2_p0', 'c2_p1', 'c2_p2', 'c2_p3', 'c2_p4', 'c2_p5', 'c2_drift'];
      final c2Vecs = c2Angles.map((a) => unitAt(a)).toList();

      // c3: 4 成员（< minSize，不触碰）
      final c3Angles = [math.pi / 4, math.pi / 4 + 0.5, math.pi / 4 + 1.0, math.pi / 4 + 1.5];
      final c3Ids = ['c3_p0', 'c3_p1', 'c3_p2', 'c3_p3'];
      final c3Vecs = c3Angles.map((a) => unitAt(a)).toList();

      final allIds = [...c1Ids, ...c2Ids, ...c3Ids];
      final allVecs = [...c1Vecs, ...c2Vecs, ...c3Vecs];

      final clusters = [
        DomainCluster(
          clusterId: 'c1',
          members: c1Ids,
          centroid: Float32List(dim),
          repPhotoId: c1Ids.first,
        ),
        DomainCluster(
          clusterId: 'c2',
          members: c2Ids,
          centroid: Float32List(dim),
          repPhotoId: c2Ids.first,
        ),
        DomainCluster(
          clusterId: 'c3',
          members: c3Ids,
          centroid: Float32List(dim),
          repPhotoId: c3Ids.first,
        ),
      ];

      final pruned = pruneDriftedDomainClusters(
        ids: allIds,
        vectors: allVecs,
        clusters: clusters,
        gate: gate,
        minSize: minSize,
      );

      // 预期输出顺序（hand-constructed）：
      // [0] c1 残留（5 成员，c1_drift 被剔除）
      // [1] c1_drift 单张簇
      // [2] c2 残留（6 成员，c2_drift 被剔除）
      // [3] c2_drift 单张簇
      // [4] c3 原样（4 成员，< minSize 不触碰）
      expect(pruned.length, equals(5));

      // [0] c1 残留
      expect(pruned[0].clusterId, equals('c1'));
      expect(pruned[0].members.length, equals(5));
      expect(pruned[0].members.contains('c1_drift'), isFalse);
      expect(pruned[0].repPhotoId, equals('c1_p0'));

      // [1] c1_drift 单张
      expect(pruned[1].clusterId, equals('__pruned__'));
      expect(pruned[1].members, equals(['c1_drift']));
      expect(pruned[1].repPhotoId, equals('c1_drift'));

      // [2] c2 残留
      expect(pruned[2].clusterId, equals('c2'));
      expect(pruned[2].members.length, equals(6));
      expect(pruned[2].members.contains('c2_drift'), isFalse);
      expect(pruned[2].repPhotoId, equals('c2_p0'));

      // [3] c2_drift 单张
      expect(pruned[3].clusterId, equals('__pruned__'));
      expect(pruned[3].members, equals(['c2_drift']));
      expect(pruned[3].repPhotoId, equals('c2_drift'));

      // [4] c3 原样（< minSize 不触碰）
      expect(pruned[4].clusterId, equals('c3'));
      expect(pruned[4].members, equals(c3Ids));
      expect(pruned[4].repPhotoId, equals('c3_p0'));
    });
  });
}
