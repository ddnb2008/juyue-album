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
const int _chainDim = 32;
List<Float32List> _chainVectors(int n, int seed, {required bool guardFixture}) {
  final r = math.Random(seed);
  final c = Float32List(_chainDim);
  var cn = 0.0;
  for (var k = 0; k < _chainDim; k++) {
    c[k] = r.nextDouble() * 2 - 1;
    cn += c[k] * c[k];
  }
  cn = math.sqrt(cn);
  for (var k = 0; k < _chainDim; k++) { c[k] /= cn; }
  // e1 任意正交于 c，e2 = c × e1。
  final e1 = Float32List(_chainDim);
  var dotCe = 0.0;
  for (var k = 0; k < _chainDim; k++) {
    e1[k] = r.nextDouble() * 2 - 1;
    dotCe += e1[k] * c[k];
  }
  for (var k = 0; k < _chainDim; k++) { e1[k] -= dotCe * c[k]; }
  var en = 0.0;
  for (var k = 0; k < _chainDim; k++) { en += e1[k] * e1[k]; }
  en = math.sqrt(en);
  for (var k = 0; k < _chainDim; k++) { e1[k] /= en; }
  final e2 = Float32List(_chainDim);
  for (var k = 0; k < _chainDim; k++) { e2[k] = c[(k + 1) % _chainDim] * e1[(k + 2) % _chainDim] - c[(k + 2) % _chainDim] * e1[(k + 1) % _chainDim]; }
  var e2n = 0.0;
  for (var k = 0; k < _chainDim; k++) { e2n += e2[k] * e2[k]; }
  e2n = math.sqrt(e2n);
  for (var k = 0; k < _chainDim; k++) { e2[k] /= e2n; }
  final out = <Float32List>[];
  if (guardFixture) {
    const step = 0.25;
    const alpha = 0.6;
    for (var i = 0; i < 40; i++) {
      final theta = i * step;
      final v = Float32List(_chainDim);
      for (var k = 0; k < _chainDim; k++) {
        v[k] = c[k] + alpha * (math.cos(theta) * e1[k] + math.sin(theta) * e2[k]);
      }
      final vn = math.sqrt(v.fold(0.0, (s, x) => s + x * x));
      for (var k = 0; k < _chainDim; k++) { v[k] /= vn; }
      out.add(v);
    }
  }
  // 单点噪声（与 parity 生成器同款）。
  while (out.length < (guardFixture ? 48 : 48)) {
    final v = Float32List(_chainDim);
    var vn = 0.0;
    for (var k = 0; k < _chainDim; k++) {
      v[k] = r.nextDouble() * 2 - 1;
      vn += v[k] * v[k];
    }
    vn = math.sqrt(vn);
    for (var k = 0; k < _chainDim; k++) { v[k] /= vn; }
    out.add(v);
  }
  return out;
}
List<int?> _chainSessions(int n, int seed) {
  final r = math.Random(seed * 7919);
  return [for (var i = 0; i < n; i++) (i ~/ 8) + (r.nextInt(2) == 0 ? 0 : 100)];
}

/// F-3 回归夹具：与终审探针 probe2.dart 逐字同序的生成器。
class SweepCase {
  const SweepCase({
    required this.n, required this.d, required this.mode,
    required this.vecs, required this.exactDup,
    required this.mergeCos, required this.sessionCos,
    required this.guard, required this.guardDelta,
    required this.useSession, required this.sids,
  });
  final int n, d, mode;
  final List<Float32List> vecs;
  final bool exactDup;
  final double mergeCos, sessionCos, guardDelta;
  final bool guard, useSession;
  final List<int> sids;
}

SweepCase makeSweepCase(int seed) {
  final r = math.Random(seed);
  final n = 5 + r.nextInt(12);
  final d = 2 + r.nextInt(7);
  final mode = r.nextInt(3);
  final vecs = <Float32List>[];
  var exactDup = false;
  for (var i = 0; i < n; i++) {
    final v = Float32List(d);
    if (i > 0 && (mode == 1 || (mode == 2 && r.nextInt(3) != 0))) {
      final p = vecs[r.nextInt(vecs.length)];
      final zero = mode == 2 && r.nextInt(5) == 0;
      for (var k = 0; k < d; k++) {
        v[k] = p[k] + (zero ? 0.0 : (r.nextDouble() - 0.5) * 0.3);
      }
    } else {
      for (var k = 0; k < d; k++) {
        v[k] = r.nextDouble() * 2 - 1;
      }
    }
    vecs.add(v);
  }
  for (var i = 0; i < n && !exactDup; i++) {
    for (var j = i + 1; j < n; j++) {
      var same = true;
      for (var k = 0; k < d; k++) {
        if (vecs[i][k] != vecs[j][k]) { same = false; break; }
      }
      if (same) { exactDup = true; break; }
    }
  }
  final mergeCos = [0.3, 0.5, 0.7, 0.85][r.nextInt(4)];
  final sessionCos = [0.3, 0.5][r.nextInt(2)];
  final guard = r.nextBool();
  final guardDelta = [0.02, 0.05, 0.15, 0.3, 0.6][r.nextInt(5)];
  final useSession = r.nextBool();
  final sids = [for (var i = 0; i < n; i++) r.nextInt(3)];
  return SweepCase(
    n: n, d: d, mode: mode, vecs: vecs, exactDup: exactDup,
    mergeCos: mergeCos, sessionCos: sessionCos, guard: guard,
    guardDelta: guardDelta, useSession: useSession, sids: sids);
}

String sig(List<DomainCluster> cs) => cs.map((c) => c.members.join(',')).join('|');

void main() {
  group('L4-4 链式守卫夹具 parity', () {
    // 布缝间隙需要真正触发守卫：多组环上相邻簇 + 单点噪声。
    for (final session in [false, true]) {
      for (final guard in [false, true]) {
        test('chain session=$session guard=$guard 10 seeds 逐成员一致', () {
          for (var seed = 1; seed <= 10; seed++) {
            final vs = _chainVectors(48, seed, guardFixture: true);
            final ids = [for (var i = 0; i < 48; i++) 'p$i'];
            final sids = session ? _chainSessions(48, seed) : null;
            final old = centroidClusterLegacy(
              ids: ids, vectors: vs, mergeCos: 0.86,
              sessionIds: sids, sessionCos: session ? 0.60 : null,
              mergeGuardDelta: guard ? 0.05 : null);
            final nu = centroidCluster(
              ids: ids, vectors: vs, mergeCos: 0.86,
              sessionIds: sids, sessionCos: session ? 0.60 : null,
              mergeGuardDelta: guard ? 0.05 : null);
            expect(sig(nu), sig(old),
              reason: 'seed=$seed session=$session guard=$guard; legacy=${sig(old)} new=${sig(nu)}');
          }
        });
      }
    }
    test('guard 真触发：guard-on 簇数严格多于 guard-off', () {
      for (var seed = 1; seed <= 10; seed++) {
        final vs = _chainVectors(48, seed, guardFixture: true);
        final ids = [for (var i = 0; i < 48; i++) 'p$i'];
        for (final session in [false, true]) {
          final sids = session ? _chainSessions(48, seed) : null;
          final off = centroidCluster(
            ids: ids, vectors: vs, mergeCos: 0.86,
            sessionIds: sids, sessionCos: session ? 0.60 : null).length;
          final on = centroidCluster(
            ids: ids, vectors: vs, mergeCos: 0.86,
            sessionIds: sids, sessionCos: session ? 0.60 : null,
            mergeGuardDelta: 0.05).length;
          expect(on, greaterThan(off),
            reason: 'seed=$seed session=$session 守卫须真阻断至少一次合并 (off=$off on=$on)');
        }
      }
    });
  });
  group('F-3 守卫阻塞语义回归（终审 7 seed）', () {
    // seed -> (n, d, mode, mergeCos, sessionCos, guardDelta)，均 guard/session on、无精确重复。
    const expected = <int, List<num>>{
      28359: [14, 5, 0, 0.3, 0.5, 0.02],
      36309: [15, 4, 0, 0.7, 0.3, 0.02],
      63441: [16, 8, 0, 0.3, 0.5, 0.3],
      68711: [13, 4, 0, 0.3, 0.3, 0.15],
      72222: [16, 5, 0, 0.5, 0.3, 0.15],
      89658: [16, 3, 0, 0.5, 0.3, 0.15],
      54296: [16, 7, 0, 0.3, 0.5, 0.15],
    };
    for (final seed in expected.keys) {
      test('seed=$seed legacy/new 分区逐成员一致', () {
        final c = makeSweepCase(seed);
        final e = expected[seed]!;
        expect(c.n, e[0]);
        expect(c.d, e[1]);
        expect(c.mode, e[2]);
        expect(c.mergeCos, e[3]);
        expect(c.sessionCos, e[4]);
        expect(c.guardDelta, e[5]);
        expect(c.guard, isTrue, reason: '该 seed 必须开启守卫');
        expect(c.useSession, isTrue, reason: '该 seed 必须开启会话');
        expect(c.exactDup, isFalse, reason: '该 seed 无精确重复向量');
        final ids = [for (var i = 0; i < c.n; i++) 'p$i'];
        final args = <String, dynamic>{
          'ids': ids, 'vectors': c.vecs, 'mergeCos': c.mergeCos,
          'sessionIds': c.sids, 'sessionCos': c.sessionCos,
          'mergeGuardDelta': c.guardDelta,
        };
        final old = centroidClusterLegacy(
          ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
          mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>,
          sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
        final nu = centroidCluster(
          ids: args['ids'] as List<String>, vectors: args['vectors'] as List<Float32List>,
          mergeCos: args['mergeCos'] as double, sessionIds: args['sessionIds'] as List<int?>,
          sessionCos: args['sessionCos'] as double?, mergeGuardDelta: args['mergeGuardDelta'] as double?);
        expect(nu.length, old.length, reason: 'seed=$seed 簇数');
        for (var i = 0; i < old.length; i++) {
          expect(nu[i].members, old[i].members,
            reason: 'seed=$seed 簇 $i；legacy=${sig(old)} new=${sig(nu)}');
        }
      });
    }
  });

}
