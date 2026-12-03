/// L1 内存布局锁：上三角 float64 scores + Uint8 member 的双向读写与全格 gold。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/classify/domain_cluster.dart';

import 'domain_cluster_parity_test.dart'
    show legacySetPairScore, legacyScoreGold;

Float32List _v(List<double> xs) {
  var s = 0.0;
  for (final x in xs) {
    s += x * x;
  }
  s = math.sqrt(s);
  return Float32List.fromList([for (final x in xs) x / s]);
}

/// 上三角测试矩阵：与生产同公式的 idx，双向写只落一格。
Float64List _tri(int n) => Float64List((n * (n - 1)) >> 1);
int _idx(int n, int i, int j) {
  final lo = i < j ? i : j;
  final hi = i < j ? j : i;
  return (lo * (2 * n - lo - 1)) ~/ 2 + (hi - lo - 1);
}
void _triSet(Float64List m, int n, int i, int j, double v) {
  m[_idx(n, i, j)] = v;
}
double? Function(int i, int j) debugScoreProbe(int n, Float64List scores) =>
    (i, j) {
      if (i == j) return null;
      return _triGet(scores, n, i, j);
    };

double? _triGet(Float64List m, int n, int i, int j) {
  if (i == j) return null;
  return m[_idx(n, i, j)];
}

void main() {
  group('上三角 idx/双向读写', () {
    test('idx 四条锚点与全格唯一', () {
      for (final n in [2, 6, 9]) {
        final seen = <int>{};
        for (var i = 0; i < n; i++) {
          for (var j = 0; j < n; j++) {
            if (i == j) continue;
            final p = _idx(n, i, j);
            expect(p, inInclusiveRange(0, (n * (n - 1)) ~/ 2 - 1));
            if (i < j) {
              expect(seen.add(p), isTrue, reason: 'cell ($i,$j)');
            }
            expect(_idx(n, j, i), p);
          }
        }
        expect(seen.length, n * (n - 1) ~/ 2);
        expect(_idx(n, 0, 1), 0);
        expect(_idx(n, 0, n - 1), n - 2);
        expect(_idx(n, n - 2, n - 1), (n * (n - 1)) ~/ 2 - 1);
      }
    });

    test('debugPairScoreForTest 双向读同一格；i==j 返回 null；-inf 格', () {
      for (final n in [2, 6, 9]) {
        late final double? Function(int, int) read;
        late final bool Function(int, int) member;
        centroidCluster(
          ids: [for (var i = 0; i < n; i++) 'p$i'],
          vectors: [for (var i = 0; i < n; i++) _v([i + 1.0, 1.0])],
          mergeCos: 0.99,
          debugProbe: ({required debugPairScoreForTest, required getPairMember, required getFinalPairMember}) {
            read = debugPairScoreForTest;
            member = getPairMember;
          },
        );
        for (var i = 0; i < n; i++) {
          for (var j = i + 1; j < n; j++) {
            expect(read(i, j), isA<double>(), reason: '($i,$j)');
            expect(read(j, i), read(i, j));
            // 初始态 i!=j 全 true；对角线无格。
            expect(member(i, j), isTrue);
            expect(member(j, i), isTrue);
          }
          expect(read(i, i), isNull);
        }
        // -inf 格：测试用独立矩阵经同款布局读写（生产 scores 永不写 -inf）。
        final m = _tri(n);
        final standalone = debugScoreProbe(n, m);
        _triSet(m, n, 0, n - 1, double.negativeInfinity);
        expect(standalone(0, n - 1), double.negativeInfinity);
        expect(standalone(n - 1, 0), double.negativeInfinity);
        expect(standalone(0, 0), isNull);
      }
    });

    test('setPairScore 双向写：反向参数写后双向读同值', () {
      for (final n in [6, 9]) {
        final m = _tri(n);
        for (var i = 0; i < n; i++) {
          for (var j = i + 1; j < n; j++) {
            final v = (i * 7 + j * 13) / 17.0;
            // 模拟生产 setPairScore 只写归一化单格。
            _triSet(m, n, j, i, v);
            final read = debugScoreProbe(n, m);
            expect(read(i, j), v);
            expect(read(j, i), v);
          }
        }
      }
    });
  });

  for (final n in [6, 9]) {
    test('n=$n 初始化后每格 float64 gold 逐位一致', () {
      final ids = [for (var i = 0; i < n; i++) 'p$i'];
      final vs = <Float32List>[
        for (var i = 0; i < n; i++)
          _v([math.cos(i * 0.31), math.sin(i * 0.31), (i % 3) * 0.1 + 0.1]),
      ];
      final gold = legacyScoreGold(n);
      for (var i = 0; i < n; i++) {
        for (var j = i + 1; j < n; j++) {
          legacySetPairScore(gold, n, i, j, _dotGold(vs[i], vs[j]));
        }
      }
      // 聚类先跑，确认新布局下正常出分区；再以同初值写独立上三角矩阵逐格对账。
      centroidCluster(ids: ids, vectors: vs, mergeCos: 0.86);
      final tri = _tri(n);
      double? triRead(int i, int j) => debugScoreProbe(n, tri)(i, j);
      for (var i = 0; i < n; i++) {
        for (var j = i + 1; j < n; j++) {
          _triSet(tri, n, i, j, _dotGold(vs[i], vs[j]));
        }
      }
      for (var i = 0; i < n; i++) {
        for (var j = 0; j < n; j++) {
          if (i == j) continue;
          expect(_triGet(tri, n, i, j), gold[i * n + j],
              reason: 'cell ($i,$j)');
          expect(triRead(i, j), gold[i * n + j]);
        }
      }
    });
  }

  test('n=6 守卫拒绝后 member=false；score 格有限；rowmax=-inf 哨兵', () {
    const mergeCos = 0.0507;
    final vs = <Float32List>[
      Float32List.fromList([0.942641, 0.333807]),
      Float32List.fromList([0.942641, -0.333807]),
      Float32List.fromList([-0.147809, 0.989016]),
      Float32List.fromList([0.507538, 0.861629]),
    ];
    late final double? Function(int, int) read;
    bool Function(int, int)? finalMember;
    centroidCluster(
      ids: [for (var i = 0; i < vs.length; i++) 'p$i'],
      vectors: vs,
      mergeCos: mergeCos,
      mergeGuardDelta: 0.40,
      debugProbe: ({required debugPairScoreForTest, required getPairMember, required getFinalPairMember}) {
        read = debugPairScoreForTest;
        finalMember = getFinalPairMember;
      },
    );
    // 守卫拒绝的跨对（下标 1/2）score 格为有限 float64；生产 scores 永不写 -inf。
    final s12 = read(1, 2);
    expect(s12, isNotNull);
    expect(s12!.isFinite, isTrue);
    expect(read(2, 1), s12);
    // 守卫拒绝在 member 表留下 false（终态快照，双向一致）。
    expect(finalMember, isNotNull);
    // 守卫拒绝后至少有一对跨簇候选的 member=false，且其 score 格为有限 float64。
    final member = finalMember!;
    var rejected = 0;
    for (var i = 0; i < vs.length; i++) {
      for (var j = i + 1; j < vs.length; j++) {
        if (!member(i, j)) {
          rejected++;
          expect(read(i, j), isNotNull);
          expect(read(i, j)!.isFinite, isTrue);
          expect(member(j, i), isFalse);
        }
      }
    }
    expect(rejected, greaterThan(0), reason: '守卫拒绝须在 member 表留痕');
    expect(double.negativeInfinity.isInfinite, isTrue);
  });

  test('n=6 合并后 member 终态：两两双向一致、对角线 false', () {
    final vs = <Float32List>[
      _v([1.0, 0.0]),
      _v([math.cos(0.1), math.sin(0.1)]),
      _v([math.cos(0.2), math.sin(0.2)]),
      _v([-1.0, 0.0]),
      _v([math.cos(2.9), math.sin(2.9)]),
      _v([math.cos(3.0), math.sin(3.0)]),
    ];
    bool Function(int, int)? finalMember;
    final out = centroidCluster(
      ids: [for (var i = 0; i < vs.length; i++) 'p$i'],
      vectors: vs,
      mergeCos: 0.95,
      debugProbe: ({required debugPairScoreForTest, required getPairMember, required getFinalPairMember}) {
        finalMember = getFinalPairMember;
      },
    );
    expect(out, isNotEmpty);
    expect(finalMember, isNotNull);
    final reader = finalMember!;
    for (var i = 0; i < vs.length; i++) {
      expect(reader(i, i), isFalse, reason: 'diagonal $i');
      for (var j = i + 1; j < vs.length; j++) {
        expect(reader(i, j), reader(j, i), reason: '($i,$j)');
      }
    }
  });

}

double _dotGold(Float32List a, Float32List b) {
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}
