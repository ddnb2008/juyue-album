import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';

import 'domain_cluster_guard_chain_test.dart'
    show makeSweepCase, centroidClusterLegacy;

void main() {
  test('F-3 永久扫描：20000 seed 新旧分区逐成员一致', () {
    const trials = 20000;
    final started = DateTime.now();
    final combos = <String, int>{};
    for (var seed = 1; seed <= trials; seed++) {
      final c = makeSweepCase(seed);
      final ids = [for (var i = 0; i < c.n; i++) 'p$i'];
      final old = centroidClusterLegacy(
        ids: ids, vectors: c.vecs, mergeCos: c.mergeCos,
        sessionIds: c.useSession ? c.sids : null,
        sessionCos: c.useSession ? c.sessionCos : null,
        mergeGuardDelta: c.guard ? c.guardDelta : null);
      final nu = centroidCluster(
        ids: ids, vectors: c.vecs, mergeCos: c.mergeCos,
        sessionIds: c.useSession ? c.sids : null,
        sessionCos: c.useSession ? c.sessionCos : null,
        mergeGuardDelta: c.guard ? c.guardDelta : null);
      final key = 'guard=${c.guard ? 1 : 0} session=${c.useSession ? 1 : 0} dup=${c.exactDup ? 1 : 0}';
      // 同分并列（只出现在含精确重复向量的组合）=已记录的既有并列规则偏差，
      // 按集合分区比较；其余组合连成员顺序都必须逐位一致。
      final legacySets = old.map((cl) => (cl.members.toList()..sort()).join(',')).toList()..sort();
      final newSets = nu.map((cl) => (cl.members.toList()..sort()).join(',')).toList()..sort();
      final partition = _setSig(legacySets) == _setSig(newSets);
      combos[key] = (combos[key] ?? 0) + (partition ? 0 : 1);
      expect(partition, isTrue,
        reason: 'seed=$seed $key n=${c.n} d=${c.d} mode=${c.mode} '
            'guardDelta=${c.guard ? c.guardDelta : null}');
      if (!c.exactDup) {
        final ordered = old.length == nu.length &&
            List.generate(old.length, (i) => old[i].members.join(',')).join('|') ==
                List.generate(nu.length, (i) => nu[i].members.join(',')).join('|');
        expect(ordered, isTrue, reason: 'seed=$seed $key 成员顺序须一致');
      }
    }
    final elapsed = DateTime.now().difference(started).inMilliseconds;
    // ignore: avoid_print
    print('[sweep] trials=$trials elapsedMs=$elapsed mismatchByCombo=$combos');
    expect(combos.values.every((v) => v == 0), isTrue);
  });
}

String _setSig(List<String> sets) => sets.join('|');
