import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';

List<DomainCluster> centroidClusterLegacy({
  required List<String> ids,
  required List<Float32List> vectors,
  required double mergeCos,
  List<int?>? sessionIds,
  double? sessionCos,
  double? mergeGuardDelta,
}) {
  assert(ids.length == vectors.length);
  assert(sessionIds == null || sessionIds.length == ids.length);
  if (ids.isEmpty) return const [];
  final useSession = sessionIds != null && sessionCos != null;
  final norms = <Float32List>[for (final v in vectors) _legacyNormalize(v)];
  final cents = <Float32List>[for (final v in norms) Float32List.fromList(v)];
  // 成员记输入下标（向量取用 O(1)，避免按 id 反查）。
  final groups = <List<int>>[
    for (var i = 0; i < ids.length; i++) [i],
  ];
  // 每组的会话集（无会话信息时为 null，不参与二次机会）。
  final sess = useSession
      ? <Set<int>?>[
          for (final sid in sessionIds) sid == null ? null : {sid},
        ]
      : <Set<int>?>[];
  // 防单链守卫：blocked[i] 记录 i 不能合并的组下标。
  final blocked = <Set<int>>[for (var i = 0; i < ids.length; i++) <int>{}];
  final floor = useSession ? math.min(mergeCos, sessionCos) : mergeCos;

  // T1: 候选对列表 + 增量更新。
  final candidates = <List<int>>[]; // [[i, j], ...]

  // 初始 O(n²) 构建候选对列表。
  for (var i = 0; i < cents.length; i++) {
    for (var j = i + 1; j < cents.length; j++) {
      candidates.add([i, j]);
    }
  }

  while (groups.length > 1 && candidates.isNotEmpty) {
    // 找最高分 eligible 候选对（O(n) 扫描候选列表）。
    int? bestA, bestB;
    var bestS = floor;
    for (final pair in candidates) {
      final i = pair[0], j = pair[1];
      if (blocked[i].contains(j)) continue;
      final s = legacyDot(cents[i], cents[j]);
      if (s <= bestS) continue;
      final eligible = s > mergeCos ||
          (useSession && sess[i] != null && sess[j] != null &&
              sess[i]!.any(sess[j]!.contains));
      if (eligible) {
        bestS = s;
        bestA = i;
        bestB = j;
      }
    }
    if (bestA == null || bestB == null) break;
    final a = bestA, b = bestB;

    // 防单链守卫：检查合并集内最差成对余弦。
    if (mergeGuardDelta != null) {
      final viaMergeGate = bestS > mergeCos;
      final guardFloor = (viaMergeGate ? mergeCos : sessionCos!) - mergeGuardDelta;
      var minPairDot = 1.0;
      for (final x in groups[a]) {
        for (final y in groups[b]) {
          final d = legacyDot(norms[x], norms[y]);
          if (d < minPairDot) minPairDot = d;
        }
      }
      if (minPairDot < guardFloor) {
        blocked[a].add(b);
        blocked[b].add(a);
        // 移除该候选对。
        candidates.removeWhere((p) => p[0] == a && p[1] == b);
        continue;
      }
    }

    // 执行合并。
    groups[a].addAll(groups[b]);
    groups.removeAt(b);
    cents.removeAt(b);
    if (useSession) {
      final sa = sess[a], sb = sess.removeAt(b);
      sess[a] = sa == null && sb == null ? null : {...?sa, ...?sb};
    }
    blocked[a] = {...blocked[a], ...blocked[b]}..remove(a)..remove(b);
    blocked.removeAt(b);

    // T1: 增量更新候选对列表。
    // 移除所有涉及 a 或 b 的旧候选对，并调整索引。
    final newCandidates = <List<int>>[];
    for (final p in candidates) {
      final i = p[0], j = p[1];
      // 跳过涉及 a 或 b 的候选对。
      if (i == a || j == a || i == b || j == b) continue;
      // 调整索引：所有 > b 的索引需要 -1。
      final newI = i > b ? i - 1 : i;
      final newJ = j > b ? j - 1 : j;
      newCandidates.add([newI, newJ]);
    }

    // 添加新的候选对：a（合并后）与所有其他簇。
    final newA = a > b ? a - 1 : a;
    for (var j = 0; j < cents.length; j++) {
      if (j == newA) continue;
      final i = newA < j ? newA : j;
      final jj = newA < j ? j : newA;
      if (!blocked[i].contains(jj)) {
        newCandidates.add([i, jj]);
      }
    }
    candidates
      ..clear()
      ..addAll(newCandidates);

    cents[newA] = _legacyCentroidOf([for (final k in groups[newA]) vectors[k]]);
  }
  // size 降序（并列按首成员输入序）。
  final order = List<int>.generate(groups.length, (i) => i)
    ..sort((x, y) {
      final c = groups[y].length.compareTo(groups[x].length);
      return c != 0 ? c : groups[x].first.compareTo(groups[y].first);
    });
  return [
    for (var n = 0; n < order.length; n++)
      () {
        final g = groups[order[n]];
        final cent = cents[order[n]];
        // rep=质心最近（cos 最大，严格大于才换——并列保持先出现者）。
        var rep = g[0];
        var repCos = legacyDot(_legacyNormalize(vectors[g[0]]), cent);
        for (final k in g.skip(1)) {
          final s = legacyDot(_legacyNormalize(vectors[k]), cent);
          if (s > repCos) {
            repCos = s;
            rep = k;
          }
        }
        return DomainCluster(
          clusterId: n.toString(),
          members: [for (final k in g) ids[k]],
          centroid: cent,
          repPhotoId: ids[rep],
        );
      }(),
  ];
}


// Test-only reference: verbatim pre-2026-11-23 implementation (renamed helpers).
Float32List _legacyNormalize(Float32List v) {
  var n = 0.0;
  for (var i = 0; i < v.length; i++) { n += v[i] * v[i]; }
  n = math.sqrt(n);
  final o = Float32List(v.length);
  if (n == 0) return o;
  for (var i = 0; i < v.length; i++) { o[i] = v[i] / n; }
  return o;
}
Float32List _legacyCentroidOf(List<Float32List> vs) {
  final c = Float32List(vs.first.length);
  for (final v in vs) { for (var i = 0; i < c.length; i++) { c[i] += v[i]; } }
  for (var i = 0; i < c.length; i++) { c[i] /= vs.length; }
  return _legacyNormalize(c);
}
double legacyDot(Float32List a, Float32List b) {
  var s = 0.0;
  for (var i = 0; i < a.length; i++) { s += a[i] * b[i]; }
  return s;
}
/// 修订 4 parity 数据：d=32，随机中心+高斯噪声成簇+25% 单点；
/// seed 可复现。mergeCos=0.50 保证每个 seed 都真有合并。
/// 修订 4 parity 数据：d=32，随机中心+高斯噪声成簇（约 8-14 组，
/// 组内 cos 跨越 mergeCos 两侧）+ 大量单点。seed 可复现。
List<Float32List> _genVectors(int n, int seed) {
  const d = 32;
  final r = math.Random(seed);
  final out = <Float32List>[];
  while (out.length < n) {
    final nClusters = 8 + r.nextInt(7);
    final clusterSizes = <int>[];
    for (var c = 0; c < nClusters; c++) { clusterSizes.add(2 + r.nextInt(3)); }
    for (final sz in clusterSizes) {
      if (out.length >= n) break;
      final center = Float32List(d);
      var cn = 0.0;
      for (var k = 0; k < d; k++) {
        center[k] = r.nextDouble() * 2 - 1;
        cn += center[k] * center[k];
      }
      cn = math.sqrt(cn);
      for (var k = 0; k < d; k++) { center[k] /= cn; }
      // 噪声尺度在 0.08~0.30 间交替：部分组内 cos>0.86，部分<0.86。
      final noise = (r.nextDouble() < 0.5 ? 0.08 : 0.30);
      final actual = math.min(sz, n - out.length);
      for (var t = 0; t < actual; t++) {
        final v = Float32List(d);
        for (var k = 0; k < d; k++) {
          final g = math.sqrt(-2 * math.log(1 - r.nextDouble())) *
              math.cos(2 * math.pi * r.nextDouble());
          v[k] = center[k] + noise * g;
        }
        final vn = math.sqrt(v.fold(0.0, (sum, x) => sum + x * x));
        for (var k = 0; k < d; k++) { v[k] /= vn; }
        out.add(v);
      }
    }
    // 剩余填单点随机单位向量。
    while (out.length < n) {
      final v = Float32List(d);
      var vn = 0.0;
      for (var k = 0; k < d; k++) {
        v[k] = r.nextDouble() * 2 - 1;
        vn += v[k] * v[k];
      }
      vn = math.sqrt(vn);
      for (var k = 0; k < d; k++) { v[k] /= vn; }
      out.add(v);
    }
  }
  return out;
}
/// 修订 4：sessionIds 来自随机拍摄时间戳（buildSessionIds 同款时间链）。
List<int?> _randomSessionIds(int n, int seed) {
  final r = math.Random(seed * 7919);
  final timesMs = <String, int?>{};
  for (var i = 0; i < n; i++) {
    timesMs['p$i'] = r.nextInt(5) * 15 * 60 * 1000;
  }
  return buildSessionIds(
    ids: [for (var i = 0; i < n; i++) 'p$i'],
    timesMs: timesMs,
    gapMin: 30,
  );
}

/// L1 上三角格参考：旧 scores[i*n+j] 的写读语义（测试内全矩阵算术参考）。
Float64List legacyScoreGold(int n) => Float64List(n * n);

/// 测试专用全格写：镜像生产 setPairScore 的对称写，供逐格 gold 对照。
void legacySetPairScore(Float64List gold, int n, int i, int j, double v) {
  gold[i * n + j] = v;
  gold[j * n + i] = v;
}

String _sig(List<DomainCluster> cs) =>
    cs.map((c) => c.members.join(',')).join('|');
void main() {
  group('centroidCluster parity', () {
  test('legacy vs incremental, clustered generator', () {
  const mergeCos = 0.78, sessionCos = 0.60, guardDelta = 0.05;
  for (final n in [20, 40, 80, 200, 600]) {
    for (var seed = 1; seed <= 20; seed++) {
      final vs = _genVectors(n, seed);
      final ids = [for (var i = 0; i < n; i++) 'p$i'];
      for (final session in [false, true]) {
        for (final guard in [false, true]) {
          List<int?>? sids;
          if (session) { sids = _randomSessionIds(n, seed); }
          final args = <String, dynamic>{
            'ids': ids, 'vectors': vs, 'mergeCos': mergeCos,
            if (session) 'sessionIds': sids,
            if (session) 'sessionCos': sessionCos,
            if (guard) 'mergeGuardDelta': guardDelta,
          };
          final old = centroidClusterLegacy(
            ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
            mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>?,
            sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
          final nu = centroidCluster(
            ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
            mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>?,
            sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
          expect(old.length, lessThan(n), reason: 'n=$n seed=$seed session=$session guard=$guard must have merges');
          expect(nu.length, old.length, reason: 'n=$n seed=$seed session=$session guard=$guard counts');
          for (var i = 0; i < old.length; i++) {
            expect(nu[i].members, old[i].members, reason: 'n=$n seed=$seed session=$session guard=$guard cluster $i; legacy=${_sig(old)} new=${_sig(nu)}');
          }
        }
      }
    }
  }
  for (final seed in [1, 2]) {
    final n = 2000;
    final vs = _genVectors(n, seed);
    final ids = [for (var i = 0; i < n; i++) 'p$i'];
    final cases = <Map<String, dynamic>>[
      {'ids': ids, 'vectors': vs, 'mergeCos': mergeCos},
      {'ids': ids, 'vectors': vs, 'mergeCos': mergeCos, 'sessionIds': _randomSessionIds(n, seed), 'sessionCos': sessionCos, 'mergeGuardDelta': guardDelta},
    ];
    for (final args in cases) {
      final t0 = DateTime.now();
      final old = centroidClusterLegacy(
        ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
        mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>?,
        sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
      final t1 = DateTime.now();
      final nu = centroidCluster(
        ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
        mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>?,
        sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
      final t2 = DateTime.now();
      // ignore: avoid_print
      print('n=2000 seed=$seed legacy=${t1.difference(t0).inMilliseconds}ms new=${t2.difference(t1).inMilliseconds}ms');
      expect(_sig(nu), _sig(old), reason: 'n=2000 seed=$seed parity');
    }
  }
  });
  });
}
