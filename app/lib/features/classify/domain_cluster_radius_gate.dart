/// 簇后 95 分位半径门（b3-cluster-radius-gate T1）：纯函数宽度审计，
/// 对成簇结果按成员到质心余弦距离 P95 超阈值的簇按递减 mergeCos 有限轮
/// 重拆，残差再走一次更严阈值；仍超阈者原样保留并计入审计。
///
/// 机制参考 PhotoPrism（AGPL-3.0）p95 radius + ×0.95 递减 + ≤6 轮 +
/// 残差 core 第二遍，零源码复制；阈值用本 App 向量重新标定（T0 离线标定）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'domain_cluster.dart';

/// 半径衰减系数（每轮 mergeCos 乘此值）。
const double kRadiusDecay = 0.95;

/// 最大重拆轮数（硬上限，任何路径不得超出）。
const int kRadiusMaxRounds = 6;

/// 残差第二遍 mergeCos 缩放系数（更严）。
const double kResidualMergeScale = 0.85;

/// 最小成员数（低于此值的簇不参与半径门审计）。
const int kRadiusMinMembers = 3;

/// d 域（文档文本）最大接受半径（T0 标定值）。
const double kDocMaxRadius = 0.12;

/// s 域（截图）最大接受半径（T0 标定值）。
const double kScreenMaxRadius = 0.08;

/// c 域（视觉）最大接受半径（T0 标定值）。
const double kVisualMaxRadius = 0.20;

/// 半径门审计计数（四 int 全可序列化，跨 isolate 带到主线程日志）。
class RadiusGateAudit {
  const RadiusGateAudit({
    required this.scanned,
    this.split = 0,
    this.rounds = 0,
    this.residual = 0,
  });

  /// 扫描的超阈簇数（members >= kRadiusMinMembers 且 radius > maxRadius）。
  final int scanned;

  /// 实际执行拆分的簇数（== scanned，因所有超阈簇都尝试拆分）。
  final int split;

  /// 累计使用的轮数（每簇 1..6，残差轮不计入）。
  final int rounds;

  /// 残差第二遍后仍超阈的簇数（原样保留，不丢成员）。
  final int residual;
}

/// 局部归一化（不 import domain_cluster 的私有 _normalize）。
Float32List _normalizeLocal(Float32List v) {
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

/// 局部点积（不 import domain_cluster 的 dot）。
double _dotLocal(Float32List a, Float32List b) {
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

/// 成员到质心的 95 分位余弦距离（R1 钉死公式）。
///
/// 逐成员单位化后与也已单位化的质心点积，cos 夹到 [0,1]（负值为异常
/// 数据按 0 处理）；把 cos 值升序排序，索引 i = min(n-1, ceil(0.95*n)-1)，
/// 返回 1 - cos_sorted[i]；空输入返 0。
///
/// **禁止**改为「对 1-cos 升序取同位」——n=3 的 [0.99,0.95,0.70] 本公式
/// =0.01，反向公式=0.30；实测 d=0.146/s=0.066/c=0.185 与候选阈值都建立在
/// 前者之上。
double memberP95CosRadius(Float32List centroid, List<Float32List> memberVectors) {
  if (memberVectors.isEmpty) return 0.0;
  final normCentroid = _normalizeLocal(centroid);
  final cosValues = <double>[
    for (final v in memberVectors)
      math.max(0.0, math.min(1.0, _dotLocal(_normalizeLocal(v), normCentroid))),
  ];
  cosValues.sort();
  final n = cosValues.length;
  final index = math.min(n - 1, (0.95 * n).ceil() - 1);
  return 1.0 - cosValues[index];
}

/// 半径门审计（返审计载体）。
({List<DomainCluster> clusters, RadiusGateAudit audit}) applyRadiusGateAudited({
  required List<DomainCluster> clusters,
  required Map<String, Float32List> vectors,
  required Map<String, int?> sessionIds,
  required double mergeCos,
  required double maxRadius,
  double? sessionCos,
  double? mergeGuardDelta,
}) {
  return _applyRadiusGateImpl(
    clusters: clusters,
    vectors: vectors,
    sessionIds: sessionIds,
    mergeCos: mergeCos,
    maxRadius: maxRadius,
    sessionCos: sessionCos,
    mergeGuardDelta: mergeGuardDelta,
  );
}

/// 半径门（只返簇列表，审计丢弃）。
List<DomainCluster> applyRadiusGate({
  required List<DomainCluster> clusters,
  required Map<String, Float32List> vectors,
  required Map<String, int?> sessionIds,
  required double mergeCos,
  required double maxRadius,
  double? sessionCos,
  double? mergeGuardDelta,
}) {
  return _applyRadiusGateImpl(
    clusters: clusters,
    vectors: vectors,
    sessionIds: sessionIds,
    mergeCos: mergeCos,
    maxRadius: maxRadius,
    sessionCos: sessionCos,
    mergeGuardDelta: mergeGuardDelta,
  ).clusters;
}

({List<DomainCluster> clusters, RadiusGateAudit audit}) _applyRadiusGateImpl({
  required List<DomainCluster> clusters,
  required Map<String, Float32List> vectors,
  required Map<String, int?> sessionIds,
  required double mergeCos,
  required double maxRadius,
  double? sessionCos,
  double? mergeGuardDelta,
}) {
  var scanned = 0;
  var splitCount = 0;
  var totalRounds = 0;
  var residualCount = 0;

  final output = <DomainCluster>[];

  for (final cluster in clusters) {
    if (cluster.members.length < kRadiusMinMembers) {
      output.add(cluster);
      continue;
    }

    final memberVecs = [for (final id in cluster.members) vectors[id]!];
    final radius = memberP95CosRadius(cluster.centroid, memberVecs);

    if (radius <= maxRadius) {
      output.add(cluster);
      continue;
    }

    // This cluster needs splitting.
    scanned++;
    var currentClusters = [cluster];
    var roundsUsed = 0;

    // Main loop: up to kRadiusMaxRounds.
    for (var round = 1; round <= kRadiusMaxRounds; round++) {
      final nextClusters = <DomainCluster>[];

      for (final c in currentClusters) {
        if (c.members.length < kRadiusMinMembers) {
          nextClusters.add(c);
          continue;
        }

        final cVecs = [for (final id in c.members) vectors[id]!];
        final cRadius = memberP95CosRadius(c.centroid, cVecs);

        if (cRadius <= maxRadius) {
          nextClusters.add(c);
          continue;
        }

        // Re-cluster this sub-cluster with decreased mergeCos.
        final subIds = c.members;
        final subVectors = [for (final id in subIds) vectors[id]!];
        final subSessionIds = [for (final id in subIds) sessionIds[id]];

        final subClusters = centroidCluster(
          ids: subIds,
          vectors: subVectors,
          mergeCos: mergeCos * math.pow(kRadiusDecay, round),
          sessionIds: subSessionIds,
          sessionCos: sessionCos,
          mergeGuardDelta: mergeGuardDelta,
        );

        // Prefix ids with __radius__.
        for (final sc in subClusters) {
          nextClusters.add(DomainCluster(
            clusterId: '__radius__${sc.clusterId}',
            members: sc.members,
            centroid: sc.centroid,
            repPhotoId: sc.repPhotoId,
          ));
        }
      }

      currentClusters = nextClusters;
      roundsUsed = round;

      // Check if all sub-clusters are within threshold.
      var allOk = true;
      for (final c in currentClusters) {
        if (c.members.length >= kRadiusMinMembers) {
          final cVecs = [for (final id in c.members) vectors[id]!];
          final cRadius = memberP95CosRadius(c.centroid, cVecs);
          if (cRadius > maxRadius) {
            allOk = false;
            break;
          }
        }
      }

      if (allOk) break;
    }

    totalRounds += roundsUsed;

    // Residual pass: for clusters still over after main loop.
    final finalClusters = <DomainCluster>[];
    for (final c in currentClusters) {
      if (c.members.length < kRadiusMinMembers) {
        finalClusters.add(c);
        continue;
      }

      final cVecs = [for (final id in c.members) vectors[id]!];
      final cRadius = memberP95CosRadius(c.centroid, cVecs);

      if (cRadius <= maxRadius) {
        finalClusters.add(c);
        continue;
      }

      // Re-cluster with stricter threshold (residual pass).
      final subIds = c.members;
      final subVectors = [for (final id in subIds) vectors[id]!];
      final subSessionIds = [for (final id in subIds) sessionIds[id]];

      final subClusters = centroidCluster(
        ids: subIds,
        vectors: subVectors,
        mergeCos: mergeCos * kResidualMergeScale,
        sessionIds: subSessionIds,
        sessionCos: sessionCos,
        mergeGuardDelta: mergeGuardDelta,
      );

      for (final sc in subClusters) {
        finalClusters.add(DomainCluster(
          clusterId: '__radius__${sc.clusterId}',
          members: sc.members,
          centroid: sc.centroid,
          repPhotoId: sc.repPhotoId,
        ));
      }
    }

    // Check if any still over after residual pass.
    for (final c in finalClusters) {
      if (c.members.length >= kRadiusMinMembers) {
        final cVecs = [for (final id in c.members) vectors[id]!];
        final cRadius = memberP95CosRadius(c.centroid, cVecs);
        if (cRadius > maxRadius) {
          residualCount++;
        }
      }
    }

    splitCount++;
    output.addAll(finalClusters);
  }

  return (
    clusters: output,
    audit: RadiusGateAudit(
      scanned: scanned,
      split: splitCount,
      rounds: totalRounds,
      residual: residualCount,
    ),
  );
}
