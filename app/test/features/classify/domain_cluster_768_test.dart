import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/classify/domain_cluster.dart';

void main() {
  test('Domain cluster 768-d fixture validates local-mode visual clustering', () async {
    // Load fixture
    final fixturePath = 'test/fixtures/local_mode/cluster_768_fixture.json';
    final fixtureFile = File(fixturePath);
    if (!await fixtureFile.exists()) {
      throw StateError('Fixture not found: $fixturePath');
    }

    final fixtureJson =
        jsonDecode(await fixtureFile.readAsString()) as Map<String, dynamic>;
    final photos = (fixtureJson['photos'] as List).cast<Map<String, dynamic>>();
    final expected = fixtureJson['expect'] as Map<String, dynamic>;

    // Extract data for clustering
    final ids = <String>[];
    final vectors = <Float32List>[];
    final timesMs = <String, int?>{};

    for (final p in photos) {
      final id = p['id'] as String;
      final vecList = (p['vec'] as List).cast<double>();
      final timeMs = p['time_ms'] as int?;

      ids.add(id);
      vectors.add(Float32List.fromList(vecList));
      timesMs[id] = timeMs;
    }

    // Run clustering with local-mode config (visual domain)
    final sessionIds = buildSessionIds(
      ids: ids,
      timesMs: timesMs,
      gapMin: 30,
    );

    final clusters = centroidCluster(
      ids: ids,
      vectors: vectors,
      mergeCos: 0.92,
      sessionIds: sessionIds,
      sessionCos: 0.385,
      mergeGuardDelta: 0.40,
    );

    // Assert cluster count
    expect(clusters.length, equals(expected['n_clusters']),
        reason: 'Cluster count should match expected');
    // L1 内存布局断言：新紧凑表下结果仍为完整分区（成员数守恒）。
    expect(clusters.fold<int>(0, (sum, c) => sum + c.members.length), ids.length,
        reason: '768 夹具分区须覆盖全部输入（上三角改造守恒）');

    // Assert each cluster's membership
    final expectedClusters =
        (expected['clusters'] as List).cast<Map<String, dynamic>>();

    for (var i = 0; i < clusters.length; i++) {
      final c = clusters[i];
      final exp = expectedClusters[i];

      expect(c.members.length, equals(exp['size']),
          reason: 'Cluster ${c.clusterId} size');
      expect(c.members, equals(exp['members'].cast<String>()),
          reason: 'Cluster ${c.clusterId} members');
    }
  });
}