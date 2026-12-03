/// 端侧质心合并聚类（2026-09-27 SO 载体分流 Task 5）：三域
///（DOC 文本 / SCREEN / VISUAL 视觉）共用，替代 FC 云端聚类与
/// 簇后抽组。
///
/// 算法与 P0 v2 merge_clusters（及旧 cluster_controller
/// _mergeLabelsByCentroid）同构的 Dart 移植：①每图自成单簇
/// ②迭代找质心 cos 最大且 ≥mergeCos 的两簇合并（质心=成员均值后
/// 归一，合并即时重算）③直到无对可并。单张簇原样返回（size=1，
/// 去留由调用方决定）。rep=质心最近成员（cos 最大，并列取先出现）。
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// 性能计数器（T1 性能测试用）。
int _dotCallCount = 0;

/// 结构锁计数器：候选对检查次数（全局选对 + recomputeRow 扫描），
/// 断言每轮 O(k) 选对 + 事件驱动的 O(k) 重算。
int _candidateExaminedCount = 0;


/// 重置候选对检查计数（测试用）。
void resetCandidateExaminedCount() {
  _candidateExaminedCount = 0;
}

/// 获取候选对检查计数（测试用）。
int getCandidateExaminedCount() => _candidateExaminedCount;

/// 重置性能计数器（测试前调用）。
void resetDotCallCount() {
  _dotCallCount = 0;
}

/// 获取当前性能计数值。
int getDotCallCount() => _dotCallCount;

class DomainCluster {
  const DomainCluster({
    required this.clusterId,
    required this.members,
    required this.centroid,
    required this.repPhotoId,
  });

  /// 本函数内的序号 id（'0','1',…）；正式 d/s/c 前缀 id 由调用方
  /// （cluster_controller 三域编排）按域重编。
  final String clusterId;

  /// 成员照片 id（保持输入相对顺序）。
  final List<String> members;

  /// 归一化质心（成员均值归一）。
  final Float32List centroid;

  /// 质心最近成员。
  final String? repPhotoId;
}

/// 质心合并聚类。输入向量无须归一（内部归一）；空输入返回空。
/// 输出按 size 降序（并列按首成员输入序）——调用方按序编正式 id，
/// 重跑编号稳定。
///
/// 会话内二次机会（S1b，2026-09-28，仅 c 实拍域传参）：可并条件 =
/// `cos>mergeCos`（跨会话照常）∪ `同会话 ∧ cos>sessionCos`——修"同一拍摄
/// 会话内视觉差异大（cos 0.4~0.8）被拆散"（bug 家族）。会话 id 由
/// [buildSessionIds] 按拍摄时间链预计算（下标与 [ids] 对齐，null=无时间不
/// 参与）；两单元同会话 = 任一成员会话 id 相等（合并后会话集取并）。
/// 不传 sessionIds/sessionCos 时行为与旧版逐位一致。
///
/// 防单链传导守卫（P1，2026-10-25）：`mergeGuardDelta` 非 null 时启用。
/// 合并前检查合并集内最差成对余弦，低于 `guardFloor` 则阻断该合并。
/// `guardFloor = (bestS > mergeCos ? mergeCos : sessionCos!) - mergeGuardDelta`。
/// 实证定值 δ=0.40（552真库：δ0.02-0.20全碎裂545组；0.40→356组、最大组44→12）。
///
/// 2026-11-24 L4-4：固定索引空间 + rowmax 惰性选对（每轮 O(k)）。簇身份=
/// groups[x].first（root，最小成员），alive 升序复刻旧紧凑序；blocked 存
/// 紧凑下标且值永不重编号（按旧实现的 blocked 漂移复刻，见步骤 3-4）；member 每位
/// 仿旧候选表（守卫拒绝删对、合并只为 i 重加对）；评分矩阵一次性物化，
/// 合并只重算 i 的质心行列。并列取最小 i 再最小 j（旧候选表顺序并列无
/// 实测数据，plan 钦定规则，记录为有意偏差）。
List<DomainCluster> centroidCluster({
  required List<String> ids,
  required List<Float32List> vectors,
  required double mergeCos,
  List<int?>? sessionIds,
  double? sessionCos,
  double? mergeGuardDelta,
  void Function({
          required double? Function(int i, int j) debugPairScoreForTest,
          required bool Function(int i, int j) getPairMember,
          required bool Function(int i, int j) getFinalPairMember,
        })?
      debugProbe,
}) {
  assert(ids.length == vectors.length);
  assert(sessionIds == null || sessionIds.length == ids.length);
  if (ids.isEmpty) return const [];
  final useSession = sessionIds != null && sessionCos != null;
  final n = ids.length;
  final norms = <Float32List>[for (final v in vectors) _normalize(v)];
  final cents = <Float32List>[for (final v in norms) Float32List.fromList(v)];
  // 成员记输入下标（向量取用 O(1)，避免按 id 反查）；死簇=空列表。
  final groups = <List<int>>[
    for (var i = 0; i < n; i++) [i],
  ];
  final sess = useSession
      ? <Set<int>?>[
          for (final sid in sessionIds) sid == null ? null : {sid},
        ]
      : <Set<int>?>[];
  // 固定下标空间：簇身份=root（groups[x].first），alive 升序 = 旧版紧凑序。
  final alive = <int>[for (var i = 0; i < n; i++) i];
  final rankOf = <int, int>{for (var i = 0; i < n; i++) i: i};
  final blocked = List<Set<int>>.generate(n, (_) => <int>{});
  final rowsByRank = List<Set<int>>.generate(n, (_) => <int>{});
  // legacy 候选成员：初值全 true；守卫拒绝撤一对；合并后只给 i 重加对。
  // Uint8 全矩阵候选资格表（1 B/格）；语义等价旧 List<List<bool>>，
  // 仅状态存取经 getPairMember/setPairMember，禁止裸下标访问。
  final member = Uint8List(n * n);
  void setPairMember(int i, int j, bool ok) {
    member[i * n + j] = ok ? 1 : 0;
  }
  bool getPairMember(int i, int j) => member[i * n + j] != 0;
  for (var i = 0; i < n; i++) {
    for (var j = i + 1; j < n; j++) {
      setPairMember(i, j, true);
      setPairMember(j, i, true);
    }
  }
  final floor = useSession ? math.min(mergeCos, sessionCos) : mergeCos;

  // 上三角 float64：n(n-1)/2 个 float64 格（等效 4 B/格），idx 内部归一化；
  // rowmax/rowarg 至多 16n B，属忽略余量不计入 debugClusterBytesForTest。
  final scores = Float64List((n * (n - 1)) >> 1);
  int idx(int i, int j) {
    assert(i != j);
    final lo = i < j ? i : j;
    final hi = i < j ? j : i;
    return (lo * (2 * n - lo - 1)) ~/ 2 + (hi - lo - 1);
  }
  // 每轮 O(k) 选对 + 惰性校验；矩阵只在两簇合并时重算其行/列。
  final rowmax = Float64List(n);
  final rowarg = Int32List(n);
  for (var i = 0; i < n; i++) {
    rowmax[i] = double.negativeInfinity;
    rowarg[i] = i;
  }

  double cosAt(int i, int j) => scores[idx(i, j)];

  double? debugPairScoreForTest(int i, int j) {
    if (i == j) return null;
    return scores[idx(i, j)];
  }

  void setPairScore(int i, int j, double v) {
    final at = idx(i, j);
    scores[at] = v;
  }

  // 测试缝在聚类完成后一次性暴露：只读 score getter + 初始/终态 member getter。

  bool validPair(int i, int j) {
    if (i == j || groups[j].isEmpty || !getPairMember(i, j)) {
      return false;
    }
    // legacy 候选扫描查的是较小紧凑下标一侧的 blocked（blocked[lo] 含 hi），
    // 不是调用行自己的 blocked——合并/漂移后两侧集合不对称，必须按 lo/hi 判。
    final ri = rankOf[i]!, rj = rankOf[j]!;
    if (ri < rj ? blocked[i].contains(rj) : blocked[j].contains(ri)) {
      return false;
    }
    final s = cosAt(i, j);
    return s > mergeCos ||
        (useSession && sess[i] != null && sess[j] != null &&
            sess[i]!.any(sess[j]!.contains));
  }

  void recomputeRow(int i) {
    var best = double.negativeInfinity;
    var bestJ = i;
    for (final j in alive) {
      _candidateExaminedCount++;
      if (!validPair(i, j)) {
        continue;
      }
      final s = cosAt(i, j);
      // 升序扫描 + 严格大于 = 并列保留最小下标 j（与旧版候选表顺序一致）。
      if (s > best) {
        best = s;
        bestJ = j;
      }
    }
    rowmax[i] = best;
    rowarg[i] = bestJ;
  }

  for (var i in alive) {
    for (var j in alive) {
      if (j <= i) continue;
      setPairScore(i, j, dot(cents[i], cents[j]));
    }
  }
  for (final i in alive) {
    recomputeRow(i);
  }

  void addBlocked(int row, int rank) {
    if (blocked[row].add(rank)) rowsByRank[rank].add(row);
  }

  void clearBlockedRow(int row) {
    for (final r in blocked[row]) {
      rowsByRank[r].remove(row);
    }
    blocked[row].clear();
  }

  while (alive.length > 1) {
    // 全局 rowmax 最大、严格大于 floor；并列取最小 root。
    var bi = -1;
    var best = floor;
    for (final i in alive) {
      _candidateExaminedCount++;
      final s = rowmax[i];
      if (s > best) {
        best = s;
        bi = i;
      }
    }
    if (bi < 0) {
      break;
    }
    final a = bi;
    var b = rowarg[a];
    // 惰性校验：rowmax 记录的 arg 可能已失效（会话/成员/阻塞/质心变化）。
    if (!validPair(a, b)) {
      recomputeRow(a);
      continue;
    }
    final bestS = best;
    if (mergeGuardDelta != null) {
      final viaMergeGate = bestS > mergeCos;
      final guardFloor = (viaMergeGate ? mergeCos : sessionCos!) - mergeGuardDelta;
      var minPairDot = 1.0;
      for (final x in groups[a]) {
        for (final y in groups[b]) {
          final d = dot(norms[x], norms[y]);
          if (d < minPairDot) minPairDot = d;
        }
      }
      if (minPairDot < guardFloor) {
        // legacy 对紧凑下标下 block；两组都记，行/列两套倒排同步。
        addBlocked(a, rankOf[b]!);
        addBlocked(b, rankOf[a]!);
        setPairMember(a, b, false);
        setPairMember(b, a, false);
        recomputeRow(a);
        recomputeRow(b);
        continue;
      }
    }

    // 1. 合并成员/会话/质心（旧序：groups[a] 在前）。
    groups[a].addAll(groups[b]);
    groups[b] = <int>[];
    if (useSession) {
      final sa = sess[a], sb = sess[b];
      sess[a] = sa == null && sb == null ? null : {...?sa, ...?sb};
      sess[b] = null;
    }
    cents[a] = _centroidOf([for (final k in groups[a]) vectors[k]]);

    // 2. 从 alive 移除 b（b 的 rank 必须在移除前取）。
    final bRank = rankOf[b]!;
    final aRank = rankOf[a]!;
    final kBefore = alive.length;
    final oldAlive = List<int>.from(alive);
    rankOf.remove(b);

    // 3. blocked 并集：legacy 在旧紧凑下标上 union 后 remove(a)/remove(b)，
    // 值本身不再重编号——旧实现的 blocked 漂移（Q1），此处按 legacy 复刻；
    // 漂移令 blocked 值与当前簇身份解耦，是旧实现的固有行为而非产品特性。
    final aOldRank = aRank; // a<b：新 aRank == 旧 a 的紧凑下标
    final union = <int>{...blocked[a], ...blocked[b]}..remove(aOldRank)..remove(bRank);
    clearBlockedRow(a);
    for (final r in union) {
      addBlocked(a, r);
    }

    // 4. 紧凑下标漂移：旧 rank r+1 的簇移入 r。legacy 的步骤 4 只处理
    // 原本「被 rank r+1 阻塞」的行（它们的 blocked 值 r+1 此时恰好指该簇），
    // 若新 rank r 不再阻塞则把该对放回候选。扫 rowsByRank[r+1]（旧倒排），
    // 不能用 contains(newRank == r) 判定——那是恒真式，循环体永不执行。
    // 此处不能调用 validPair：rankOf 仍是旧 rank，须用新 rank r 直接判阻塞
    // + 内联原有资格条件（mergeCos / 同会话）。
    for (var r = bRank; r < kBefore - 1; r++) {
      final hi = oldAlive[r + 1]; // 旧 rank r+1 的簇，现移入 rank r
      for (final x in rowsByRank[r + 1].toList()) {
        if (x == a || x == hi || rankOf[x] == null || rankOf[x]! > r) continue;
        if (!getPairMember(x, hi) || groups[hi].isEmpty) continue;
        if (blocked[x].contains(r)) continue; // 新 rank 仍阻塞：非新增有效对
        final s = cosAt(x, hi);
        if (s > rowmax[x] && (s > mergeCos ||
            (useSession && sess[x] != null && sess[hi] != null &&
                sess[x]!.any(sess[hi]!.contains)))) {
          rowmax[x] = s;
          rowarg[x] = hi;
        }
      }
    }
    // 一次性压缩 alive + rankOf，完成后 rank 与最终状态一致。
    for (var r = bRank; r < kBefore - 1; r++) {
      final y = oldAlive[r + 1];
      alive[r] = y;
      rankOf[y] = r;
    }
    alive.removeLast();

    // 5. 新质心的行/列（对称写）。
    for (final t in alive) {
      if (t == a) continue;
      final v = dot(cents[a], cents[t]);
      setPairScore(a, t, v);
    }

    // 6. i 的成员资格按 legacy 追加规则（以并集后的 blocked 判）。
    for (final j in alive) {
      if (j == a) continue;
      final lo = a < j ? a : j;
      final hi = a < j ? j : a;
      final ok = !blocked[lo].contains(rankOf[hi]!);
      setPairMember(a, j, ok);
      setPairMember(j, a, ok);
    }

    // 7. 重算 a 行；其他行的失效/新增按事件精确更新。
    recomputeRow(a);
    for (final x in alive) {
      if (x == a) continue;
      if (rowarg[x] == b || rowarg[x] == a) {
        recomputeRow(x);
      } else if (getPairMember(x, a) &&
          cosAt(x, a) > rowmax[x] &&
          (cosAt(x, a) > mergeCos ||
              (useSession && sess[x] != null && sess[a] != null &&
                  sess[x]!.any(sess[a]!.contains)))) {
        rowmax[x] = cosAt(x, a);
        rowarg[x] = a;
      }
    }
  }
  debugProbe?.call(
    debugPairScoreForTest: debugPairScoreForTest,
    getPairMember: getPairMember,
    getFinalPairMember: getPairMember,
  );
  // size 降序（并列按首成员输入序）。
  final order = <int>[for (final r in alive) r]
    ..sort((x, y) {
      final c = groups[y].length.compareTo(groups[x].length);
      return c != 0 ? c : groups[x].first.compareTo(groups[y].first);
    });
  return [
    for (var idx = 0; idx < order.length; idx++)
      () {
        final g = groups[order[idx]];
        final cent = cents[order[idx]];
        // rep=质心最近（cos 最大，严格大于才换——并列保持先出现者）。
        var rep = g[0];
        var repCos = dot(_normalize(vectors[g[0]]), cent);
        for (final k in g.skip(1)) {
          final s = dot(_normalize(vectors[k]), cent);
          if (s > repCos) {
            repCos = s;
            rep = k;
          }
        }
        return DomainCluster(
          clusterId: idx.toString(),
          members: [for (final k in g) ids[k]],
          centroid: cent,
          repPhotoId: ids[rep],
        );
      }(),
  ];
}

/// 单一内存形状公式（字节）：4n(n-1) scores + n² member + 8dn norms/cents。
@visibleForTesting
int debugClusterBytesForTest(int n, {required int d}) =>
    4 * n * (n - 1) + n * n + 8 * d * n;

Float32List _normalize(Float32List v) {
  var n = 0.0;
  for (var i = 0; i < v.length; i++) {
    n += v[i] * v[i];
  }
  n = math.sqrt(n);
  final o = Float32List(v.length);
  if (n == 0) return o;
  for (var i = 0; i < v.length; i++) {
    o[i] = v[i] / n;
  }
  return o;
}

/// 质心=成员均值后归一（零范数安全：返回零向量，永不与之合并）。
Float32List _centroidOf(List<Float32List> vs) {
  final c = Float32List(vs.first.length);
  for (final v in vs) {
    for (var i = 0; i < c.length; i++) {
      c[i] += v[i];
    }
  }
  for (var i = 0; i < c.length; i++) {
    c[i] /= vs.length;
  }
  return _normalize(c);
}

@visibleForTesting
double dot(Float32List a, Float32List b) {
  _dotCallCount++;
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

/// 拍摄会话 id（S1b）：照片按拍摄时间（epoch 毫秒）升序，相邻间隔
/// >[gapMin] 分钟断链，每段一个 id。无时间（null）返回 null——不参与
/// 会话二次机会。[timesMs] 与 [ids] 对齐。入参须与聚类输入同序。
List<int?> buildSessionIds({
  required List<String> ids,
  required Map<String, int?> timesMs,
  int gapMin = 30,
}) {
  final order = List<int>.generate(ids.length, (i) => i)
    ..sort((a, b) {
      final ta = timesMs[ids[a]], tb = timesMs[ids[b]];
      if (ta == null && tb == null) return a.compareTo(b);
      if (ta == null) return 1;
      if (tb == null) return -1;
      final c = ta.compareTo(tb);
      return c != 0 ? c : a.compareTo(b);
    });
  final out = List<int?>.filled(ids.length, null);
  var cur = -1;
  int? prev;
  for (final i in order) {
    final t = timesMs[ids[i]];
    if (t == null) continue;
    if (prev != null && t - prev > gapMin * 60000) cur++;
    if (cur < 0) cur = 0;
    out[i] = cur;
    prev = t;
  }
  return out;
}
