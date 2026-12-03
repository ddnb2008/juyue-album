/// T1 gate × minSize sweep decision-support tool.
/// 纯函数 sweep over synthetic fixture，产出 gate 定档报告。
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/classify/cluster_service.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';

Float32List _v(List<double> xs) {
  var n = 0.0;
  for (final x in xs) {
    n += x * x;
  }
  n = math.sqrt(n);
  return Float32List.fromList([for (final x in xs) x / n]);
}

/// 与 x 轴夹角 θ 的单位向量（2D）。
Float32List _ang(double theta) => _v([math.cos(theta), math.sin(theta)]);

/// 构建 synthetic fixture：34 张照片，分布在 d/s/c 三域。
/// d 域：2 个 6 张簇（每簇 5 张紧对 + 1 张漂移成员）+ 3 个单例。
///   - d0 簇漂移成员 NN-cos≈0.83（被剔于所有 gate）
///   - d1 簇漂移成员 NN-cos≈0.86（被剔于 gate≥0.88）
/// s 域：1 个 6 张簇（5 张紧对 + 1 张漂移成员）+ 2 个单例。
///   - s0 簇漂移成员 NN-cos≈0.91（被剔于 gate≥0.92）
/// c 域：1 个 5 张簇（4 张紧对 + 1 张漂移成员）+ 1 个单例。
///   - c0 簇漂移成员 NN-cos≈0.87（被剔于 gate≥0.88）
/// 总计：34 张照片（15+8+11）。
Map<String, dynamic> _buildSyntheticFixture() {
  final ids = <String>[];
  final vectors = <Float32List>[];
  final domains = <String>[]; // 'd', 's', 'c'

  // d 域：15 张
  // 簇 d0：5 张紧对（角度 0-0.2，cos≈0.98）+ 1 张漂移（角度 0.78，NN-cos≈0.83）
  for (var i = 0; i < 5; i++) {
    ids.add('d0_$i');
    vectors.add(_ang(i * 0.05)); // 紧对成员，角度 0, 0.05, 0.1, 0.15, 0.2
    domains.add('d');
  }
  ids.add('d0_drift');
  vectors.add(_ang(0.78)); // 漂移成员，距最近紧对成员(0.2rad)角差0.58，cos≈0.83
  domains.add('d');

  // 簇 d1：同样构造，漂移 NN-cos≈0.86
  for (var i = 0; i < 5; i++) {
    ids.add('d1_$i');
    vectors.add(_ang(math.pi + i * 0.05)); // 紧对成员
    domains.add('d');
  }
  ids.add('d1_drift');
  vectors.add(_ang(math.pi + 0.736)); // 漂移成员，距最近紧对成员角差0.536，cos≈0.86
  domains.add('d');

  // d 域 3 个单例
  for (var i = 0; i < 3; i++) {
    ids.add('d_single_$i');
    vectors.add(_ang(2 * math.pi * i / 3 + 0.5)); // 分散方向
    domains.add('d');
  }

  // s 域：8 张
  // 簇 s0：5 张紧对 + 1 张漂移（NN-cos≈0.91）
  for (var i = 0; i < 5; i++) {
    ids.add('s0_$i');
    vectors.add(_ang(0.5 + i * 0.05)); // 紧对成员，角度 0.5-0.7
    domains.add('s');
  }
  ids.add('s0_drift');
  vectors.add(_ang(0.5 + 0.627)); // 漂移成员，距最近紧对成员(0.7rad)角差0.427，cos≈0.91
  domains.add('s');

  // s 域 2 个单例
  for (var i = 0; i < 2; i++) {
    ids.add('s_single_$i');
    vectors.add(_ang(2 * math.pi * i / 2 + 1.0));
    domains.add('s');
  }

  // c 域：11 张
  // 簇 c0：4 张紧对 + 1 张漂移（NN-cos≈0.87）
  for (var i = 0; i < 4; i++) {
    ids.add('c0_$i');
    vectors.add(_ang(1.0 + i * 0.05)); // 紧对成员，角度 1.0-1.15
    domains.add('c');
  }
  ids.add('c0_drift');
  vectors.add(_ang(1.0 + 0.708)); // 漂移成员，距最近紧对成员(1.15rad)角差0.558，cos≈0.87
  domains.add('c');

  // c 域 1 个单例
  ids.add('c_single_0');
  vectors.add(_ang(2.5));
  domains.add('c');

  return {
    'ids': ids,
    'vectors': vectors,
    'domains': domains,
  };
}

/// 按域聚类（简化版，仅用于 sweep）。
Map<String, List<DomainCluster>> _clusterByDomain(
  List<String> ids,
  List<Float32List> vectors,
  List<String> domains,
) {
  final result = <String, List<DomainCluster>>{};

  for (final domain in ['d', 's', 'c']) {
    final domainIndices = <int>[];
    for (var i = 0; i < ids.length; i++) {
      if (domains[i] == domain) {
        domainIndices.add(i);
      }
    }

    if (domainIndices.isEmpty) continue;

    final domainIds = domainIndices.map((i) => ids[i]).toList();
    final domainVectors = domainIndices.map((i) => vectors[i]).toList();

    final clusters = centroidCluster(
      ids: domainIds,
      vectors: domainVectors,
      mergeCos: 0.80,
    );

    result[domain] = clusters;
  }

  return result;
}

void main() {
  test('gate×minSize sweep over fixture', () async {
    final fixture = _buildSyntheticFixture();
    final ids = fixture['ids'] as List<String>;
    final vectors = fixture['vectors'] as List<Float32List>;
    final domains = fixture['domains'] as List<String>;

    // 按域聚类
    final domainClusters = _clusterByDomain(ids, vectors, domains);

    final results = <Map<String, dynamic>>[];

    // gate × minSize 网格
    final gates = [0.84, 0.86, 0.88, 0.90, 0.92];
    final minSizes = [4, 6, 8];

    for (final gate in gates) {
      for (final minSize in minSizes) {
        // 各域分别 prune
        final allPruned = <DomainCluster>[];
        final evictedPerDomain = <String, int>{};

        for (final entry in domainClusters.entries) {
          final domain = entry.key;
          final clusters = entry.value;

          // 收集该域的所有照片 id 和向量
          final domainIds = <String>[];
          final domainVectors = <Float32List>[];
          final domainIndices = <int>[];
          for (var i = 0; i < ids.length; i++) {
            if (domains[i] == domain) {
              domainIds.add(ids[i]);
              domainVectors.add(vectors[i]);
              domainIndices.add(i);
            }
          }

          final pruned = pruneDriftedDomainClusters(
            ids: domainIds,
            vectors: domainVectors,
            clusters: clusters,
            gate: gate,
            minSize: minSize,
          );

          allPruned.addAll(pruned);

          // 统计被剔照片数（原簇成员总数 - prune 后非单张簇成员数）
          final originalCount = domainIds.length;
          final singletonCount = pruned.where((c) => c.members.length == 1).length;

          // 被剔照片 = 新增单张簇数（原有单张簇保留，新增的是被剔出来的）
          // 简化：统计 prune 后单张簇数 - prune 前单张簇数
          final originalSingletons = clusters.where((c) => c.members.length == 1).length;
          final newSingletons = singletonCount - originalSingletons;
          evictedPerDomain[domain] = newSingletons.clamp(0, originalCount);
        }

        // 计算指标
        final nClusters = allPruned.length;
        final singletonClusters = allPruned.where((c) => c.members.length == 1);
        final singletonShare = nClusters > 0
            ? singletonClusters.length / nClusters
            : 0.0;
        final maxSize = allPruned.isEmpty
            ? 0
            : allPruned.map((c) => c.members.length).reduce(math.max);

        results.add({
          'gate': gate,
          'minSize': minSize,
          'nClusters': nClusters,
          'singletonShare': singletonShare,
          'maxSize': maxSize,
          'evictedPerDomain': evictedPerDomain,
        });
      }
    }

    // 写报告文件
    final reportPath = 'test/tools/cluster_gate_sweep_report.json';
    final reportFile = File(reportPath);
    await reportFile.parent.create(recursive: true);
    await reportFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(results),
    );

    // 验证报告文件存在
    expect(await reportFile.exists(), isTrue, reason: '报告文件应落盘');

    // 验证网格覆盖全部 15 组
    expect(results.length, 15, reason: 'gate×minSize 网格应为 15 组');

    // 验证每组都有必需指标
    for (final r in results) {
      expect(r, containsPair('gate', isA<double>()));
      expect(r, containsPair('minSize', isA<int>()));
      expect(r, containsPair('nClusters', isA<int>()));
      expect(r, containsPair('singletonShare', isA<double>()));
      expect(r, containsPair('maxSize', isA<int>()));
      expect(r, containsPair('evictedPerDomain', isA<Map>()));
    }

    // 验证 gate 阈值覆盖
    final actualGates = results.map((r) => r['gate'] as double).toSet();
    expect(actualGates, equals(gates.toSet()), reason: 'gate 应覆盖 5 个阈值');

    // 验证 minSize 覆盖
    final actualMinSizes = results.map((r) => r['minSize'] as int).toSet();
    expect(actualMinSizes, equals(minSizes.toSet()), reason: 'minSize 应覆盖 3 个值');
  });
}