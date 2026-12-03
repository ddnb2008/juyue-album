// T2 incremental path prune test（批③ T2，2026-11-05）
// 增量聚类路径 NN-cos 质检门测试：3 既有簇 + 5 新照片，验证新成员过 gate

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/cluster_service.dart';
import 'package:juyue_album/features/classify/domain_cluster.dart';

import '../../helpers/vec_kit.dart';

void main() {
  group('T2 incremental path prune', () {
    test('增量 fixture：3 既有簇 + 5 新照片，新成员过 gate', () {
      const gate = 0.88;
      const minSize = 6;
      final dim = 768;

      // 构造 3 个既有簇质心（模拟已有簇）
      // 簇 A：8 个紧密向量（0°-0.14rad，步长 0.02rad）
      // 簇 B：7 个紧密向量（π/4-π/4+0.12rad）
      // 簇 C：6 个紧密向量（π/2-π/2+0.10rad）
      final existingCentroids = <String, Float32List>{
        'c0001': Float32List.fromList(List.generate(dim, (i) {
          if (i < 2) return i == 0 ? 1.0 : 0.0;
          return 0.0;
        })),
        'c0002': Float32List.fromList(List.generate(dim, (i) {
          if (i < 2) return i == 0 ? math.cos(math.pi / 4) : math.sin(math.pi / 4);
          return 0.0;
        })),
        'c0003': Float32List.fromList(List.generate(dim, (i) {
          if (i < 2) return i == 0 ? 0.0 : 1.0;
          return 0.0;
        })),
      };

      // 构造 5 个新照片（增量批次）
      // 3 个紧密匹配簇 A（小角度差，NN-cos > gate）
      // 1 个紧密匹配簇 B
      // 1 个离群者（大角度差，与所有簇质心 cos < gate，但会被新簇逻辑处理）
      final newPhotoIds = ['p_new1', 'p_new2', 'p_new3', 'p_new4', 'p_new5'];
      final newVectors = [
        unitAt(0.05),  // 匹配簇 A
        unitAt(0.07),  // 匹配簇 A
        unitAt(0.09),  // 匹配簇 A
        unitAt(math.pi / 4 + 0.03),  // 匹配簇 B
        unitAt(math.pi),  // 离群（π rad，与所有簇质心 cos < 0）
      ];

      // 模拟 assignIncremental（简化版：分配到最近质心）
      final res = <AssignResult>[];
      final centroids = existingCentroids.values.toList();

      for (var i = 0; i < newPhotoIds.length; i++) {
        final pid = newPhotoIds[i];
        final v = newVectors[i];

        var bestCos = -1.0;
        var bestIdx = -1;

        for (var j = 0; j < centroids.length; j++) {
          final c = cosBetween(v, centroids[j]);
          if (c > bestCos) {
            bestCos = c;
            bestIdx = j;
          }
        }

        // mergeCos 阈值（使用 visual 域默认 0.80）
        const mergeCos = 0.80;
        if (bestCos >= mergeCos && bestIdx >= 0) {
          res.add(AssignResult(
            photoId: pid,
            clusterIdx: bestIdx,
            dist: bestCos,
            createdNew: false,
          ));
        } else {
          res.add(AssignResult(
            photoId: pid,
            clusterIdx: -1,
            dist: bestCos,
            createdNew: true,
          ));
        }
      }

      // 从 AssignResult 构建 DomainCluster 列表
      final byIdx = <int, List<AssignResult>>{};
      for (final r in res) {
        byIdx.putIfAbsent(r.clusterIdx, () => []).add(r);
      }

      final clusters = <DomainCluster>[];
      for (final e in byIdx.entries) {
        final members = e.value;
        final centroid = Float32List(dim);
        for (final m in members) {
          final v = newVectors[newPhotoIds.indexOf(m.photoId)];
          for (var k = 0; k < centroid.length; k++) {
            centroid[k] += v[k] / members.length;
          }
        }
        final tempCid = members.first.createdNew
            ? 'new_${e.key}'
            : 'merge_${e.key}';
        clusters.add(DomainCluster(
          clusterId: tempCid,
          members: [for (final m in members) m.photoId],
          centroid: centroid,
          repPhotoId: members.first.photoId,
        ));
      }

      // 调用 prune
      final pruned = pruneDriftedDomainClusters(
        ids: newPhotoIds,
        vectors: newVectors,
        clusters: clusters,
        gate: gate,
        minSize: minSize,
      );

      // 验证：每个新成员（若分配到既有簇）在簇内的 NN-cos ≥ gate
      // （仅检查并入既有簇的多成员簇，单成员簇无 NN-cos 可计算）
      for (final c in pruned) {
        if (c.clusterId.startsWith('merge_') && c.members.length > 1) {
          // 这是并入既有簇的多成员结果
          // 验证：簇内新成员间 NN-cos ≥ gate
          final memberVectors = <Float32List>[];
          for (final pid in c.members) {
            memberVectors.add(newVectors[newPhotoIds.indexOf(pid)]);
          }

          for (var i = 0; i < memberVectors.length; i++) {
            var maxCos = 0.0;
            for (var j = 0; j < memberVectors.length; j++) {
              if (i == j) continue;
              final cos = cosBetween(memberVectors[i], memberVectors[j]);
              if (cos > maxCos) maxCos = cos;
            }
            expect(maxCos, greaterThanOrEqualTo(gate),
                reason: '成员 ${c.members[i]} NN-cos=$maxCos < gate=$gate');
          }
        }
      }

      // 额外验证：prune 不会把紧密组合错误拆分
      // 前 3 个照片（p_new1/p_new2/p_new3）应该在同一簇
      final clusterForNew1 = pruned.firstWhere((c) => c.members.contains('p_new1'));
      expect(clusterForNew1.members, containsAll(['p_new2', 'p_new3']),
          reason: '前 3 个紧密照片应在同一簇');
    });
  });
}