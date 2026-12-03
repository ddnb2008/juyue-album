/// P2（助手内部性能批 2026-11-30）：配对物化 + SIMD 共享助手 pairing.dart。
/// 标量参照从旧代码逐字搬入（_scalarHammingPairs / _scalarCosPairs），锁逐对相同。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/dedup/dedup_pre.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart'
    show groupByPairs;
import 'package:juyue_album/features/dedup/pairing.dart';

/// 全量基准（n=1 万 / 2 万，分钟级）与严格比值门（SIMD ≥ 2 倍）只在
/// `--dart-define=PAIRING_BENCH_FULL=true` 的隔离量测里跑；默认套件跑 n=2577、只锁
/// 「SIMD 没退化成标量」（比值 ≥ 1.5）。台账数字来自隔离量测。
const bool kFullBench = bool.fromEnvironment('PAIRING_BENCH_FULL');

const int kDim = 1152;

int _rnd64(math.Random r) => (r.nextInt(1 << 32) << 32) | r.nextInt(1 << 32);

Float32List _randomUnit(math.Random r, int dim) {
  final v = Float32List(dim);
  var n2 = 0.0;
  for (var i = 0; i < dim; i++) {
    final x = r.nextDouble() * 2 - 1;
    v[i] = x;
    n2 += x * x;
  }
  final s = math.sqrt(n2);
  for (var i = 0; i < dim; i++) {
    v[i] = v[i] / s;
  }
  return v;
}

/// 与 a 余弦恰为 cos 的向量：b = cos·ân + sin·ê，ê ⊥ â（取 â 的前两维）。
Float32List _atCos(Float32List a, double cos) {
  var n = 0.0;
  for (final x in a) {
    n += x * x;
  }
  n = math.sqrt(n);
  final a0 = a[0] / n, a1 = a[1] / n;
  final e01 = math.sqrt(a0 * a0 + a1 * a1);
  final sin = math.sqrt(1 - cos * cos);
  final b = Float32List(a.length);
  for (var i = 0; i < a.length; i++) {
    b[i] = cos * a[i] / n;
  }
  b[0] += sin * (-a1 / e01);
  b[1] += sin * (a0 / e01);
  return b;
}

// ---- 旧实现参照（逐字搬自 P2 之前的 dedup_service / dedup_pre 双循环）----

List<(int, int)> _scalarHammingPairs(List<int> h, int maxDist) {
  final out = <(int, int)>[];
  for (var i = 0; i < h.length; i++) {
    for (var j = i + 1; j < h.length; j++) {
      var x = h[i] ^ h[j];
      var dist = 0;
      while (x != 0) {
        dist++;
        x &= x - 1;
      }
      if (dist <= maxDist) out.add((i, j));
    }
  }
  return out;
}

double _scalarCos(Float32List a, Float32List b) {
  if (a.length != b.length) return 0.0; // #209：混合维度不可比
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

List<(int, int, double)> _scalarCosPairs(
    List<Float32List> unit, double minCos) {
  final out = <(int, int, double)>[];
  for (var i = 0; i < unit.length; i++) {
    for (var j = i + 1; j < unit.length; j++) {
      final s = _scalarCos(unit[i], unit[j]);
      if (s >= minCos) out.add((i, j, s));
    }
  }
  return out;
}

Float32List _refNormalize(Float32List v) {
  var n2 = 0.0;
  for (var i = 0; i < v.length; i++) {
    n2 += v[i] * v[i];
  }
  final s = math.sqrt(n2);
  final o = Float32List(v.length);
  if (s == 0) return o;
  for (var i = 0; i < v.length; i++) {
    o[i] = v[i] / s;
  }
  return o;
}

void main() {
  test(
      'hammingPairs 与旧双循环参照逐对相同（随机 64 位哈希 3,000 个 + 埋 5 对阈值边界：距离恰 6 与 7）',
      () {
    final r = math.Random(11);
    final h = [for (var i = 0; i < 3000; i++) _rnd64(r)];
    const mask6 = 0x3F; // 低 6 位
    const mask7 = 0x7F; // 低 7 位
    final planted = <int>[];
    for (var k = 0; k < 5; k++) {
      final i = 101 + k * 600;
      h[i + 1] = h[i] ^ mask6; // 距离恰 6 → 阈值 6 入选
      h[i + 2] = h[i] ^ mask7; // 距离恰 7 → 阈值 6 排除
      planted.add(i);
    }
    final arr = Int64List.fromList(h);
    final got = hammingPairs(arr, 6);
    expect(got, _scalarHammingPairs(h, 6));
    for (final i in planted) {
      expect(got, contains((i, i + 1)), reason: '距离恰 6 的边界对须入选');
      expect(got, isNot(contains((i, i + 2))), reason: '距离恰 7 的边界对须排除');
    }
    final got7 = hammingPairs(arr, 7);
    expect(got7, _scalarHammingPairs(h, 7));
    for (final i in planted) {
      expect(got7, contains((i, i + 2)));
    }
  });

  test(
      'cosPairs 与标量参照逐对相同（余弦差 ≤ 1e-6；埋 cos 恰在 0.94±1e-4 的边界对；含长度非 4 倍数的向量）',
      () {
    final r = math.Random(23);
    final unit = <Float32List>[
      for (var i = 0; i < 240; i++) _randomUnit(r, kDim),
      // 非 4 倍数维度（尾段标量路径）与混合维度（恒不比）
      for (var i = 0; i < 12; i++) _randomUnit(r, 1150),
      for (var i = 0; i < 6; i++) _randomUnit(r, 1149),
      for (var i = 0; i < 3; i++) _randomUnit(r, 7),
    ];
    // 近重复（cos 0.95～0.9999，float32 累加误差最大的区间）与窗下对（排除）
    for (var i = 0; i < 30; i++) {
      unit.add(_atCos(unit[i * 8], 0.95 + (i % 5) * 0.0125));
    }
    for (final c in [0.90, 0.9399, 0.5]) {
      unit.add(_atCos(unit[3], c));
    }
    unit.add(_atCos(unit[5], 1.0)); // cos 恰 1
    final hi = _atCos(unit[0], 0.94 + 1e-4); // 入选
    final lo = _atCos(unit[0], 0.94 - 1e-4); // 排除
    final hiOdd = _atCos(unit[240], 0.94 + 1e-4); // 1150 维尾段路径
    final loOdd = _atCos(unit[240], 0.94 - 1e-4);
    unit.addAll([hi, lo, hiOdd, loOdd]);
    final iHi = unit.length - 4, iLo = unit.length - 3;
    final iHiOdd = unit.length - 2, iLoOdd = unit.length - 1;

    final got = cosPairs(unit, 0.94);
    final ref = _scalarCosPairs(unit, 0.94);
    expect([for (final e in got) (e.$1, e.$2)], [for (final e in ref) (e.$1, e.$2)]);
    var maxDiff = 0.0;
    for (var k = 0; k < got.length; k++) {
      maxDiff = math.max(maxDiff, (got[k].$3 - ref[k].$3).abs());
    }
    // ignore: avoid_print
    print('[pairing-test] cos max|simd-scalar|=$maxDiff pairs=${got.length}');
    expect(maxDiff, lessThanOrEqualTo(1e-6));
    expect(got.length, greaterThan(30), reason: '近重复对须入选，参照才有量');
    final pairs = {for (final e in got) (e.$1, e.$2)};
    expect(pairs, contains((0, iHi)));
    expect(pairs, isNot(contains((0, iLo))));
    expect(pairs, contains((240, iHiOdd)), reason: '非 4 倍数维度的尾段路径同样入选');
    expect(pairs, isNot(contains((240, iLoOdd))));
  });

  test('stage2Merge 经 cosPairs 后：已知相似向量归一组、边界向量不归并（与旧分组相同）',
      () {
    Float32List vec(List<double> xs) => Float32List.fromList(xs);
    final x = vec([1, 0.08, 0]);
    final y = vec([0.99, 0.05, 0]); // 与 x cos≈0.994
    final z = vec([0, 0, 1]); // 正交
    final wIn = _atCos(x, 0.97 + 2e-4); // 恰在 cosMin 上侧 → 并入
    // 恰在下侧 → 不并。在 x–z 平面内转：y 离 x 仅 1.7°，在 xy 平面里无论
    // 转向哪一侧，wOut 都会离 y 或 wIn 不到阈值角（单链并组，旧实现同样会并）。
    final nx = math.sqrt(1 + 0.08 * 0.08);
    const cOut = 0.97 - 2e-4;
    final sOut = math.sqrt(1 - cOut * cOut);
    final wOut = vec([cOut / nx, cOut * 0.08 / nx, sOut]);
    final vecs = [x, y, z, wIn, wOut];
    final ids = ['x', 'y', 'z', 'wIn', 'wOut'];
    final r = stage2Merge(PreDedupVecInput(vecIds: ids, vecs: vecs, cosMin: 0.97));
    expect(r.groups, hasLength(1));
    expect(r.groups.single.members, containsAll(['x', 'y', 'wIn']));
    expect(r.groups.single.members, isNot(contains('wOut')));
    expect(r.groups.single.members, isNot(contains('z')));
    expect(r.skip.containsKey('wOut'), isFalse);
    // 旧分组参照：标量配对（含 #209 守卫）+ groupByPairs
    final unit = [for (final v in vecs) _refNormalize(v)];
    final refPairs = [
      for (final (i, j, _) in _scalarCosPairs(unit, 0.97)) (ids[i], ids[j]),
    ];
    final refGroups = {for (final g in groupByPairs(refPairs)) g.toSet()};
    expect({for (final g in r.groups) g.members.toSet()}, refGroups);
  });

  test('基准：n=2577/10000/20000 配对毫秒数（标量 vs SIMD），n=2577 时 SIMD ≥ 1.5 倍（PAIRING_BENCH_FULL 下 ≥ 2 倍）',
      () {
    final r = math.Random(5);
    final sizes = kFullBench ? [2577, 10000, 20000] : [2577];
    final runs = kFullBench ? 1 : 2;
    for (final n in sizes) {
      final h = Int64List.fromList([for (var i = 0; i < n; i++) _rnd64(r)]);
      final swH = Stopwatch()..start();
      hammingPairs(h, 6);
      swH.stop();
      final unit = [for (var i = 0; i < n; i++) _randomUnit(r, kDim)];
      // 预热（JIT 优化）
      final warm = unit.take(64).toList();
      _scalarCosPairs(warm, 0.94);
      cosPairs(warm, 0.94);
      // 标量版 2 万是十分钟量级：只量到 1 万；2 万只量 SIMD，不外推。
      final doScalar = n <= 10000;
      var scalarBest = double.infinity;
      var simdBest = double.infinity;
      for (var run = 0; run < runs; run++) {
        var sw = Stopwatch()..start();
        if (doScalar) {
          _scalarCosPairs(unit, 0.94);
          sw.stop();
          scalarBest = math.min(scalarBest, sw.elapsedMicroseconds / 1000);
          sw = Stopwatch()..start();
        }
        cosPairs(unit, 0.94);
        sw.stop();
        simdBest = math.min(simdBest, sw.elapsedMicroseconds / 1000);
      }
      final pairs = n * (n - 1) ~/ 2;
      // ignore: avoid_print
      print('[pairing-bench] n=$n dim=$kDim pairs=$pairs '
          'hamming=${swH.elapsedMilliseconds}ms '
          'cos scalar=${doScalar ? '${scalarBest.toStringAsFixed(1)}ms' : 'skipped'} '
          'simd=${simdBest.toStringAsFixed(1)}ms '
          'ratio=${doScalar ? (scalarBest / simdBest).toStringAsFixed(2) : 'n/a'} '
          'simd_us/pair=${(simdBest * 1000 / pairs).toStringAsFixed(3)}');
      if (n == 2577) {
        final minRatio = kFullBench ? 2.0 : 1.5;
        expect(scalarBest / simdBest, greaterThanOrEqualTo(minRatio),
            reason: 'n=2577 时 SIMD 须 ≥ $minRatio 倍于标量（退化成标量≈1.0；12-01 实测满载 2.00、隔离 2.33）');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 15)));
}
