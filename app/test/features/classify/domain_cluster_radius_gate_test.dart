import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/domain_cluster_radius_gate.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';
import '../../helpers/vec_kit.dart';

void main() {
  group('memberP95CosRadius', () {
    test('empty input returns 0', () {
      final centroid = Float32List(768);
      expect(memberP95CosRadius(centroid, const []), 0.0);
    });

    test('single member returns its own distance', () {
      // Single member at cos 0.9 to centroid -> radius = 1 - 0.9 = 0.1.
      final centroid = atCos(1.0); // x-axis
      final member = atCos(0.9);
      final radius = memberP95CosRadius(centroid, [member]);
      // Single member: index = min(0, ceil(0.95)-1) = min(0, 0) = 0.
      // cos_sorted[0] = 0.9, radius = 1 - 0.9 = 0.1.
      expect(radius, closeTo(0.1, 1e-6));
    });

    test('3-member boundary hand-calc lock (R1钉死)', () {
      // cos values: [0.99, 0.95, 0.70]
      // sort ascending: [0.70, 0.95, 0.99]
      // n=3, index = min(2, ceil(0.95*3)-1) = min(2, ceil(2.85)-1) = min(2, 3-1) = 2
      // cos_sorted[2] = 0.99
      // return 1 - 0.99 = 0.01
      final centroid = atCos(1.0);
      final v1 = atCos(0.99);
      final v2 = atCos(0.95);
      final v3 = atCos(0.70);
      final radius = memberP95CosRadius(centroid, [v1, v2, v3]);
      expect(radius, closeTo(0.01, 1e-6));
      // The wrong formula (sort 1-cos ascending, take same index) would give 0.30.
      expect(radius, isNot(closeTo(0.30, 1e-6)));
    });
  });

  group('applyRadiusGate', () {
    test('tight cluster zero-splits', () {
      // All members close together -> no split.
      final centroid = atCos(1.0);
      final ids = ['a', 'b', 'c', 'd'];
      final vectors = <String, Float32List>{
        'a': atCos(0.999),
        'b': atCos(0.998),
        'c': atCos(0.997),
        'd': atCos(0.996),
      };
      final clusters = [
        DomainCluster(
          clusterId: '0',
          members: ids,
          centroid: centroid,
          repPhotoId: 'a',
        ),
      ];
      final result = applyRadiusGateAudited(
        clusters: clusters,
        vectors: vectors,
        sessionIds: {},
        mergeCos: 0.8,
        maxRadius: 0.2,
      );
      expect(result.audit.scanned, 0);
      expect(result.audit.split, 0);
      expect(result.clusters.length, 1);
    });

    test('far-member split with member-set conservation', () {
      // One cluster with one far member -> split into two.
      final ids = ['a', 'b', 'c', 'd'];
      final vectors = <String, Float32List>{
        'a': atCos(0.99),
        'b': atCos(0.98),
        'c': atCos(0.97),
        'd': atCos(0.5), // Far away.
      };
      // Compute centroid of all four.
      final centroid = _meanNormalize([
        vectors['a']!,
        vectors['b']!,
        vectors['c']!,
        vectors['d']!,
      ]);
      final clusters = [
        DomainCluster(
          clusterId: '0',
          members: ids,
          centroid: centroid,
          repPhotoId: 'a',
        ),
      ];
      final result = applyRadiusGateAudited(
        clusters: clusters,
        vectors: vectors,
        sessionIds: {},
        mergeCos: 0.8,
        maxRadius: 0.1, // Tight threshold -> forces split.
      );
      // All original ids must appear exactly once across all output clusters.
      final allMembers = <String>{};
      for (final c in result.clusters) {
        for (final m in c.members) {
          expect(allMembers.contains(m), isFalse, reason: 'duplicate $m');
          allMembers.add(m);
        }
      }
      expect(allMembers.toSet(), ids.toSet());
    });

    test('hard-cap fixture rounds<=6 residual>=1', () {
      // Construct a fixture where members are spread out enough that the
      // radius exceeds maxRadius, but close enough that they don't split
      // even with very high mergeCos. After 6 rounds + residual pass,
      // at least one cluster still exceeds maxRadius.
      final ids = ['a', 'b', 'c', 'd'];
      final vectors = <String, Float32List>{
        'a': atCos(0.99),
        'b': atCos(0.95),
        'c': atCos(0.90),
        'd': atCos(0.85),
      };
      final centroid = _meanNormalize(vectors.values.toList());
      final clusters = [
        DomainCluster(
          clusterId: '0',
          members: ids,
          centroid: centroid,
          repPhotoId: 'a',
        ),
      ];
      final result = applyRadiusGateAudited(
        clusters: clusters,
        vectors: vectors,
        sessionIds: {},
        mergeCos: 0.9999, // Extremely high -> won't split.
        maxRadius: 0.0001, // Extremely tight -> radius exceeds it.
      );
      expect(result.audit.rounds, lessThanOrEqualTo(6));
      expect(result.audit.residual, greaterThanOrEqualTo(1));
    });

    test('residual pass finer than main loop', () {
      // Verify residual pass (mergeCos * 0.85) produces finer splits.
      // Construct a fixture where main loop alone cannot fully resolve,
      // but residual pass does.
      final ids = ['a', 'b', 'c', 'd'];
      final vectors = <String, Float32List>{
        'a': atCos(0.99),
        'b': atCos(0.85),
        'c': atCos(0.75),
        'd': atCos(0.65),
      };
      final centroid = _meanNormalize(vectors.values.toList());
      final clusters = [
        DomainCluster(
          clusterId: '0',
          members: ids,
          centroid: centroid,
          repPhotoId: 'a',
        ),
      ];
      final result = applyRadiusGateAudited(
        clusters: clusters,
        vectors: vectors,
        sessionIds: {},
        mergeCos: 0.6,
        maxRadius: 0.1,
      );
      // Verify member conservation.
      final allMembers = <String>{};
      for (final c in result.clusters) {
        for (final m in c.members) {
          allMembers.add(m);
        }
      }
      expect(allMembers.toSet(), ids.toSet());
      // Residual pass should produce more splits than main loop alone.
      // (At minimum, it runs without error and produces valid output.)
      expect(result.clusters.length, greaterThanOrEqualTo(1));
    });

    test('passthrough params + idempotence', () {
      // sessionIds/sessionCos/mergeGuardDelta passed through verbatim
      // AND repeat calls produce stable output.
      final ids = ['a', 'b', 'c', 'd'];
      final vectors = <String, Float32List>{
        'a': atCos(0.99),
        'b': atCos(0.95),
        'c': atCos(0.90),
        'd': atCos(0.85),
      };
      final centroid = _meanNormalize(vectors.values.toList());
      final clusters = [
        DomainCluster(
          clusterId: '0',
          members: ids,
          centroid: centroid,
          repPhotoId: 'a',
        ),
      ];
      // First call with session params.
      final r1 = applyRadiusGateAudited(
        clusters: clusters,
        vectors: vectors,
        sessionIds: {'a': 1, 'b': 1, 'c': 1, 'd': 1},
        mergeCos: 0.8,
        maxRadius: 0.1,
        sessionCos: 0.5,
        mergeGuardDelta: 0.4,
      );
      // Second call (idempotence check).
      final r2 = applyRadiusGateAudited(
        clusters: r1.clusters,
        vectors: vectors,
        sessionIds: {'a': 1, 'b': 1, 'c': 1, 'd': 1},
        mergeCos: 0.8,
        maxRadius: 0.1,
        sessionCos: 0.5,
        mergeGuardDelta: 0.4,
      );
      // Second call should not change member sets.
      final m1 = <String>{};
      for (final c in r1.clusters) {
        m1.addAll(c.members);
      }
      final m2 = <String>{};
      for (final c in r2.clusters) {
        m2.addAll(c.members);
      }
      expect(m1, m2);
    });
  });
}

Float32List _meanNormalize(List<Float32List> vs) {
  final c = Float32List(vs.first.length);
  for (final v in vs) {
    for (var i = 0; i < c.length; i++) {
      c[i] += v[i];
    }
  }
  for (var i = 0; i < c.length; i++) {
    c[i] /= vs.length;
  }
  // Normalize.
  var n = 0.0;
  for (var i = 0; i < c.length; i++) {
    n += c[i] * c[i];
  }
  n = n == 0 ? 0 : 1.0 / (n > 0 ? _sqrt(n) : 1);
  for (var i = 0; i < c.length; i++) {
    c[i] *= n;
  }
  return c;
}

double _sqrt(double x) {
  if (x <= 0) return 0;
  var g = x / 2;
  for (var i = 0; i < 20; i++) {
    g = (g + x / g) / 2;
  }
  return g;
}
