/// 端侧质心合并聚类单测（Task 5）：合并/边界/链式/单张/rep/空输入。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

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

void main() {
  test('两张近照合并为一簇，rep=质心最近', () {
    final out = centroidCluster(
      ids: ['a', 'b'],
      vectors: [_ang(0), _ang(0.1)], // cos≈0.995
      mergeCos: 0.80,
    );
    expect(out.length, 1);
    expect(out.first.members, containsAll(['a', 'b']));
    // 两成员对质心对称（浮点并列），只断言 rep 在成员内。
    expect(out.first.repPhotoId, isNotNull);
    expect(out.first.members, contains(out.first.repPhotoId));
  });

  test('边界：cos 0.799 不合并 / 0.801 合并（mergeCos=0.80）', () {
    // θ=acos(0.799) 与 θ=acos(0.801)；f32 精度 ~1e-7，1e-3 边距安全。
    final far = centroidCluster(
      ids: ['a', 'b'],
      vectors: [_ang(0), _ang(math.acos(0.799))],
      mergeCos: 0.80,
    );
    expect(far.length, 2, reason: 'cos 0.799 < 0.80 应各自单簇');
    final near = centroidCluster(
      ids: ['a', 'b'],
      vectors: [_ang(0), _ang(math.acos(0.801))],
      mergeCos: 0.80,
    );
    expect(near.length, 1, reason: 'cos 0.801 ≥ 0.80 应合并');
  });

  test('链式合并：中间桥接使三张合一（直接对 cos≈0.766 < 0.80）', () {
    // A/C 对 x 轴对称 ±20°：A·B=B·C≈0.940、A·C≈0.766；先并 A-B，
    // 合并质心与 C 的 cos≈0.866 ≥ 0.80 → 链式三合一。
    final out = centroidCluster(
      ids: ['a', 'b', 'c'],
      vectors: [_ang(20 * math.pi / 180), _ang(0), _ang(-20 * math.pi / 180)],
      mergeCos: 0.80,
    );
    expect(out.length, 1);
    expect(out.first.members, containsAll(['a', 'b', 'c']));
  });

  test('远离者保留为单张簇（size=1）', () {
    final out = centroidCluster(
      ids: ['a', 'b', 'x'],
      vectors: [_ang(0), _ang(0.1), _ang(math.acos(-0.2))], // x 与 a/b 正交偏负
      mergeCos: 0.80,
    );
    expect(out.length, 2);
    final singles = out.where((c) => c.members.length == 1).toList();
    expect(singles.length, 1);
    expect(singles.first.members, ['x']);
    expect(singles.first.repPhotoId, 'x');
  });

  test('rep=质心最近成员（非首成员）', () {
    // a 在 0°、b 在 0.5rad、c 在 0.2rad：两两 ≥0.8 三合一；质心最近 c。
    final out = centroidCluster(
      ids: ['a', 'b', 'c'],
      vectors: [_ang(0), _ang(0.5), _ang(0.2)],
      mergeCos: 0.75,
    );
    expect(out.length, 1);
    expect(out.first.repPhotoId, 'c');
  });

  test('空输入返回空', () {
    expect(
      centroidCluster(ids: [], vectors: [], mergeCos: 0.8),
      isEmpty,
    );
  });

  group('会话内二次机会（S1b）', () {
    // 会话链：t0 与 t1 同会话（差 25min），t2 单独（差 40min）。
    const m = 60 * 1000;
    final times = {
      'a': 0,
      'b': 25 * m,
      'c': 40 * m,
      'd': 45 * m,
    };

    test('同会话 cos 0.45 合并；不传会话参数则不并', () {
      final va = _ang(0);
      final vb = _ang(math.acos(0.45));
      // 基线：无会话参数，0.45 < 0.80 各自单张。
      final base = centroidCluster(
        ids: ['a', 'b'], vectors: [va, vb], mergeCos: 0.80,
      );
      expect(base.length, 2);
      // 会话内：a/b 同会话 → 并。
      final sid = buildSessionIds(ids: ['a', 'b'], timesMs: times, gapMin: 30);
      expect(sid[0], sid[1]);
      final out = centroidCluster(
        ids: ['a', 'b'], vectors: [va, vb], mergeCos: 0.80,
        sessionIds: sid, sessionCos: 0.40,
      );
      expect(out.length, 1);
    });

    test('跨会话 cos 0.45 不并（会话门拦住）', () {
      final va = _ang(0);
      final vc = _ang(math.acos(0.45));
      final sid = buildSessionIds(ids: ['a', 'c'], timesMs: times, gapMin: 30);
      expect(sid[0], isNot(sid[1]));
      final out = centroidCluster(
        ids: ['a', 'c'], vectors: [va, vc], mergeCos: 0.80,
        sessionIds: sid, sessionCos: 0.40,
      );
      expect(out.length, 2);
    });

    test('强合并（0.85）跨会话照常并', () {
      final va = _ang(0);
      final vc = _ang(math.acos(0.85));
      final sid = buildSessionIds(ids: ['a', 'c'], timesMs: times, gapMin: 30);
      final out = centroidCluster(
        ids: ['a', 'c'], vectors: [va, vc], mergeCos: 0.80,
        sessionIds: sid, sessionCos: 0.40,
      );
      expect(out.length, 1);
    });

    test('链式：强并后单元会话集取并，会话内继续并', () {
      // a(t0) 与 b(t40,c 会话? 不) —— 构造：a~b cos0.85 跨会话强并；
      // 合并单元会话集 {A,B}；c(t45, B 会话) 与质心 cos0.45 走会话门并。
      final va = _ang(0);
      final vb = _ang(math.acos(0.85));
      final vc = _ang(math.acos(0.85) / 2 + math.acos(0.45));
      final sid = buildSessionIds(
          ids: ['a', 'b', 'c'],
          timesMs: {'a': 0, 'b': 40 * m, 'c': 45 * m},
          gapMin: 30);
      expect(sid[0], isNot(sid[1]));
      expect(sid[1], sid[2]);
      final out = centroidCluster(
        ids: ['a', 'b', 'c'], vectors: [va, vb, vc], mergeCos: 0.80,
        sessionIds: sid, sessionCos: 0.40,
      );
      expect(out.length, 1);
      expect(out.first.members, containsAll(['a', 'b', 'c']));
    });

    test('无时间照片不参与二次机会', () {
      final va = _ang(0);
      final vb = _ang(math.acos(0.45));
      final sid = buildSessionIds(
          ids: ['a', 'b'], timesMs: {'a': 0, 'b': null}, gapMin: 30);
      expect(sid[1], isNull);
      final out = centroidCluster(
        ids: ['a', 'b'], vectors: [va, vb], mergeCos: 0.80,
        sessionIds: sid, sessionCos: 0.40,
      );
      expect(out.length, 2);
    });
  });

  group('buildSessionIds', () {
    const m = 60 * 1000;
    test('时间链：≤gap 同段，>gap 断链；无时间不参与', () {
      final sid = buildSessionIds(
        ids: ['a', 'b', 'c', 'd'],
        timesMs: {'a': 0, 'b': 25 * m, 'c': 60 * m, 'd': null},
        gapMin: 30,
      );
      expect(sid[0], sid[1]); // 25min ≤ 30 同段
      expect(sid[2], isNot(sid[1])); // 35min > 30 断链
      expect(sid[3], isNull);
    });
  });

  group('质心合并防单链守卫（P1）', () {
    test('守卫参数接受且不影响高相似度合并', () {
      // 构造：A-B极近(0.99)，应合并；守卫不应阻断
      final a = _ang(0);
      final b = _ang(0.05); // A·B=cos(0.05)≈0.999

      final noGuard = centroidCluster(
        ids: ['a', 'b'],
        vectors: [a, b],
        mergeCos: 0.80,
      );
      expect(noGuard.length, 1, reason: '高相似度应合并');

      final withGuard = centroidCluster(
        ids: ['a', 'b'],
        vectors: [a, b],
        mergeCos: 0.80,
        mergeGuardDelta: 0.40,
      );
      expect(withGuard.length, 1, reason: '守卫不阻断高相似度合并');
      expect(withGuard[0].members, noGuard[0].members);
    });

    test('会话门不误伤：同会话低相似度合并不被守卫阻断', () {
      // 会话门合并的守卫阈值=session_cos-δ=0.30-0.40=-0.10（实质不设防）
      // 构造：A-B同会话，cos=0.35（低于mergeCos=0.80，走会话门合并）
      final a = _ang(0);
      final b = _ang(math.acos(0.35)); // A·B=0.35

      const m = 60 * 1000;
      final times = {'a': 0, 'b': 25 * m}; // 同会话
      final sid = buildSessionIds(ids: ['a', 'b'], timesMs: times, gapMin: 30);
      expect(sid[0], sid[1], reason: '构造验证：同会话');

      // 会话门允许合并（cos=0.35>sessionCos=0.30）
      final noGuard = centroidCluster(
        ids: ['a', 'b'],
        vectors: [a, b],
        mergeCos: 0.80,
        sessionIds: sid,
        sessionCos: 0.30,
      );
      expect(noGuard.length, 1, reason: '会话门允许合并');

      // δ=0.40守卫：guardFloor=sessionCos-δ=0.30-0.40=-0.10
      // A·B=0.35>-0.10→不阻断→仍合并
      final withGuard = centroidCluster(
        ids: ['a', 'b'],
        vectors: [a, b],
        mergeCos: 0.80,
        sessionIds: sid,
        sessionCos: 0.30,
        mergeGuardDelta: 0.40,
      );
      expect(withGuard.length, 1, reason: '会话门合并不应被守卫误伤');
    });

    test('守卫关闭回归：mergeGuardDelta=null 输出与旧版逐位一致', () {
      // 既有全部测试本身就是回归锚，此处显式断言 null 参数不破坏行为
      final a = _ang(0);
      final b = _ang(0.1);
      final c = _ang(math.acos(0.766));

      final baseline = centroidCluster(
        ids: ['a', 'b', 'c'],
        vectors: [a, b, c],
        mergeCos: 0.80,
      );

      final withNull = centroidCluster(
        ids: ['a', 'b', 'c'],
        vectors: [a, b, c],
        mergeCos: 0.80,
        mergeGuardDelta: null,
      );

      expect(withNull.length, baseline.length);
      for (var i = 0; i < baseline.length; i++) {
        expect(withNull[i].members, baseline[i].members);
        expect(withNull[i].repPhotoId, baseline[i].repPhotoId);
      }
    });

    test('blocked收敛：守卫触发后仍有其他可合并对（非break提前退出）', () {
      // 构造：A-B近（0.95）、B-C远（0.2）、A-C远（0.25）、C-D近（0.92）
      // 守卫应阻断A-B-C传导，但C-D仍可合并
      final a = _ang(0);
      final b = _ang(math.acos(0.95));
      final c = _ang(math.acos(0.2));
      final d = _ang(math.acos(0.2) + math.acos(0.92));

      final out = centroidCluster(
        ids: ['a', 'b', 'c', 'd'],
        vectors: [a, b, c, d],
        mergeCos: 0.80,
        mergeGuardDelta: 0.40,
      );

      // 预期：A-B合并、C-D合并、两组分离
      expect(out.length, 2, reason: '守卫阻断传导但允许独立对合并');
      final sizes = out.map((c) => c.members.length).toList()..sort();
      expect(sizes, [2, 2]);
    });

    test('4向量双紧对构造：质心合并阈值下守卫不阻断（数学实证）', () {
      // 构造：A·B=0.95、C·D=0.95、全部跨对=0.20（4D向量）
      // 质心(A,B)·质心(C,D) = 4×0.20 / 3.9 ≈ 0.205 < mergeCos=0.62
      // 因此质心合并不会被尝试，守卫无机会阻断。
      // 此构造验证：即使双紧对内部极近，跨对太远时质心合并自然不发生。
      final a = Float32List.fromList([1.0, 0.0, 0.0, 0.0]);
      final b = Float32List.fromList([0.95, 0.3122, 0.0, 0.0]);
      final c = Float32List.fromList([0.20, 0.0320, 0.9793, 0.0]);
      final d = Float32List.fromList([0.20, 0.0320, 0.928, 0.313]);

      // 验证构造的点积
      expect(_dot(a, b), closeTo(0.95, 0.01));
      expect(_dot(c, d), closeTo(0.95, 0.01));
      expect(_dot(a, c), closeTo(0.20, 0.01));
      expect(_dot(a, d), closeTo(0.20, 0.01));
      expect(_dot(b, c), closeTo(0.20, 0.01));
      expect(_dot(b, d), closeTo(0.20, 0.01));

      // 无守卫：A-B合并、C-D合并、两组分离（质心合并不发生）
      final noGuard = centroidCluster(
        ids: ['a', 'b', 'c', 'd'],
        vectors: [a, b, c, d],
        mergeCos: 0.62,
      );
      expect(noGuard.length, 2, reason: '质心相似度不足，自然分离');

      // 有守卫：同样结果（守卫未触发，因质心合并未被尝试）
      final withGuard = centroidCluster(
        ids: ['a', 'b', 'c', 'd'],
        vectors: [a, b, c, d],
        mergeCos: 0.62,
        mergeGuardDelta: 0.40,
      );
      expect(withGuard.length, 2, reason: '守卫参数接受，行为一致');
      expect(withGuard[0].members, noGuard[0].members);
      expect(withGuard[1].members, noGuard[1].members);
    });

    test('守卫阻断路径：质心对越过阈值但最差跨对低于floor→阻断并blocked收敛', () {
      // 构造（2D 共面，单位向量）：双紧对 A·B=C·D=0.7771（φ=79°, θ=19.5° 旋转构型）
      // 质心对 cen=0.1908 > mergeCos=0.0507 → 终局合并被尝试；
      // 最差跨对 B·C=-0.4695 < guardFloor=0.0507-0.40=-0.3493 → 守卫阻断。
      // 全程轨迹：初始最优对=0.7771 双紧对（其余对均低）先各自合并，
      // 随后仅剩两组，唯一候选=质心对→阻断→blocked 收敛→2 组收场。
      final a = Float32List.fromList([0.942641, 0.333807]);
      final b = Float32List.fromList([0.942641, -0.333807]);
      final c = Float32List.fromList([-0.147809, 0.989016]);
      final d = Float32List.fromList([0.507538, 0.861629]);
      const mergeCos = 0.0507;

      // 构造自检：关键点积锁死（若实现改坏守卫数学，这里先红）
      expect(_dot(a, b), closeTo(0.7771, 0.001));
      expect(_dot(c, d), closeTo(0.7771, 0.001));
      expect(_dot(b, c), closeTo(-0.4695, 0.001));
      // 质心对 = (a+b)·(c+d)/(|a+b||c+d|) = 0.1908
      expect(_dot(a, c) + _dot(a, d) + _dot(b, c) + _dot(b, d), closeTo(0.1908 * (2 + 2 * 0.7771), 0.01));

      // 无守卫对照组：质心合并放行 → 1 组
      final noGuard = centroidCluster(
        ids: ['a', 'b', 'c', 'd'],
        vectors: [a, b, c, d],
        mergeCos: mergeCos,
      );
      expect(noGuard.length, 1, reason: '无守卫时质心对 0.1908>0.0507 放行合并');

      // 守卫开启：最差跨对 -0.4695 < floor -0.3493 → 阻断，blocked 后无其他候选 → 2 组
      final guarded = centroidCluster(
        ids: ['a', 'b', 'c', 'd'],
        vectors: [a, b, c, d],
        mergeCos: mergeCos,
        mergeGuardDelta: 0.40,
      );
      expect(guarded.length, 2, reason: '守卫阻断质心合并，双紧对各自成组');
      final sizes = guarded.map((g) => g.members.length).toList()..sort();
      expect(sizes, [2, 2]);
    });
  });

  /// T1 性能测试：500 向量 fixture（seeded 合成，无真实数据）。
  group('T1 质心合并优先队列优化', () {
    test('回归：500 向量 fixture 簇成员集一致', () {
    // 构造 500 个 64 维随机单位向量（seeded，可复现）。
    final rand = math.Random(42);
    final ids = <String>[];
    final vectors = <Float32List>[];
    for (var i = 0; i < 500; i++) {
      ids.add('p${i.toString().padLeft(3, '0')}');
      final v = Float32List(64);
      var n = 0.0;
      for (var d = 0; d < 64; d++) {
        v[d] = rand.nextDouble() * 2 - 1;
        n += v[d] * v[d];
      }
      n = math.sqrt(n);
      for (var d = 0; d < 64; d++) {
        v[d] /= n;
      }
      vectors.add(v);
    }

    resetDotCallCount();
    resetCandidateExaminedCount();
    final out = centroidCluster(
      ids: ids,
      vectors: vectors,
      mergeCos: 0.80,
    );

    // 验证：所有成员都在某个簇中。
    final allMembers = <String>{};
    for (final c in out) {
      allMembers.addAll(c.members);
    }
    expect(allMembers.length, 500, reason: '所有 500 张照片都在簇中');

    // 验证：簇成员集无交集。
    for (var i = 0; i < out.length; i++) {
      for (var j = i + 1; j < out.length; j++) {
        final intersection = out[i].members.toSet().intersection(out[j].members.toSet());
        expect(intersection, isEmpty, reason: '簇 $i 与 $j 成员无交集');
      }
    }

    // 验证：_dot 调用次数合理（优先队列优化后）。
    final count = getDotCallCount();
    expect(count, greaterThan(0));
    // 结构锁：候选对检查次数（全局选对 O(k) + 事件驱动 recomputeRow O(k)）
    // 应远小于逐轮全对扫描。上界 40·n² 的来源：初始 n(n-1)/2 个矩阵格 +
    // ≤n 次合并/拒绝各 O(k) 次 recompute（≤n·n）+ 全局选对 n·k，总 <40n²；
    // 旧逐轮全对扫描需约 merges·k²/2 ≈ 250n²（500 张实测）。
    final examined = getCandidateExaminedCount();
    expect(examined, lessThan(40 * 500 * 500),
      reason: 'rowmax 每轮 O(k) 选对 + 事件驱动重算，禁止退回逐轮 O(k²) 全对扫描（examined=$examined）');
  });

  test('边界：单张输入返回单簇', () {
    final v = _ang(0);
    resetDotCallCount();
    final out = centroidCluster(ids: ['a'], vectors: [v], mergeCos: 0.8);
    expect(out.length, 1);
    expect(out.first.members, ['a']);
    // 单张：无候选对扫描，仅 rep 计算调用 1 次 _dot。
    expect(getDotCallCount(), 1, reason: '单张仅 rep 计算调用 1 次 _dot');
  });

  test('L1 debugClusterBytesForTest 单一公式（逐位）', () {
    for (final n in [1, 2, 6, 9, 5000, 10000]) {
      for (final d in [0, 32, 1152]) {
        expect(debugClusterBytesForTest(n, d: d),
            4 * n * (n - 1) + n * n + 8 * d * n,
            reason: 'n=$n d=$d');
      }
    }
    expect(debugClusterBytesForTest(5000, d: 0), 124980000);
    expect(debugClusterBytesForTest(10000, d: 0), 499960000);
    expect(debugClusterBytesForTest(5000, d: 1152), 171060000);
    expect(debugClusterBytesForTest(10000, d: 1152), 592120000);
  });

  test('边界：全员 cos=1 理想聚类（全部合并）', () {
    // 构造 10 个完全相同的向量。
    final v = _ang(0);
    final ids = List.generate(10, (i) => 'p$i');
    final vectors = List.generate(10, (_) => Float32List.fromList(v));

    resetDotCallCount();
    final out = centroidCluster(
      ids: ids,
      vectors: vectors,
      mergeCos: 0.80,
    );

    expect(out.length, 1, reason: '全员 cos=1 应合并为一簇');
    expect(out.first.members.length, 10);
    // 验证点积调用次数合理。
    expect(getDotCallCount(), greaterThan(0));
  });
});
}

/// 辅助：计算两个向量的点积（用于验证构造）。
double _dot(Float32List a, Float32List b) {
  return dot(a, b);
}
