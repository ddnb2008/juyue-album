/// S4c 聚类控制器 → 三域聚类编排（2026-09-27 SO 载体分流 Task 6）。
///
/// 三域（photo_meta.carrier 判定，Task 4 落库）：
/// - DOC：carrier=='doc' 且有 ocr_full_vec → 文本向量质心合并
///   （cos≥0.62 主题粒度，J1），簇 id d%04d，簇名统一由命名链产出
///   （L2 主题名；2026-09-29 起 recluster 不预写 OCR 样本名——见
///   pipeline 命名段“只筛未名簇”门）；
/// - SCREEN：carrier=='screen' 且有 visual_vec → cos≥0.80，s%04d；
/// - VISUAL：carrier ∈ {visual,lowconf,null} 且有 visual_vec →
///   cos≥0.80，c%04d。
/// 单张簇保留（size=1，isOutlier 语义由既有消费方判定）。FC 云端聚类
/// 为可选算力外包（端点未配置时整段惰性），本控制器为唯一全量入口；
/// 增量指派见 pipeline_controller._assignClustersIncremental。
///
/// 一致性契约：
/// 云端只回成员划分；派生量由端上唯一同源装配按规范化成员序重算；一致性由真实分区差分测试锁定（不再声称「零差异」）。
/// 派生量含质心/代表/memberCos；规范化成员序=输入 ids 下标升序。float32
/// 顺序累加对成员序敏感，服务端贪心合并序与端上不同，故两路都必须规范化。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../../core/db/cluster_dao.dart';
import '../local_mode/active_mode.dart';
import '../scan/ingest_controller.dart';
import 'cluster_service.dart' show pruneDriftedDomainClusters;
import 'domain_cluster.dart'
    show DomainCluster, centroidCluster, buildSessionIds;
import 'domain_cluster_radius_gate.dart'
    show
        RadiusGateAudit,
        applyRadiusGateAudited,
        kDocMaxRadius,
        kScreenMaxRadius,
        kVisualMaxRadius;
import 'fc_cluster_client.dart';
import 'radius_gate_audit_ledger.dart'
    show RadiusGateAuditLedger, kNameLossReasons;

/// FC 分区越过外层解析校验（测试注入/直调装配）时，用专用异常把
/// 非法成员交给 FC 失败分支单次回落本机重聚；不得冒成整轮 recluster 错误。
class FcPartitionException implements Exception {
  const FcPartitionException(this.message);

  final String message;

  @override
  String toString() => 'FcPartitionException: $message';
}

/// 回落诊断回调类型；定义在本文件，调用方只需传函数无需反向 import。
typedef ClusterFallback = void Function(int statusCode, String category);

/// 云端聚类回落的脱敏分类：只输出固定中文类别与状态码，绝不夹 URL/token/id。
/// 状态码从 requestFcCluster 抛出的 `云端聚类 HTTP <码>` 文案取；无码者按异常类型分。
({int code, String category}) classifyClusterFallback(Object error) {
  final text = error.toString();
  final m = RegExp(r'云端聚类 HTTP (\d+)').firstMatch(text);
  if (m != null) {
    final code = int.parse(m.group(1)!);
    final category = switch (code) {
      401 || 403 => '鉴权',
      503 => '超预算',
      400 when text.contains('pull cache miss') => '缓存未命中',
      _ => '其他',
    };
    return (code: code, category: category);
  }
  if (error is FcInlineTooLargeException) {
    return (code: 0, category: error.message);
  }
  if (error is TimeoutException) return (code: 0, category: '超时');
  if (error is SocketException || error is HandshakeException || error is HttpException) {
    return (code: 0, category: '连接');
  }
  return (code: 0, category: '其他');
}

/// 本机聚类三域内存上界（字节）。单一编码：scores=Float64List(n(n-1)/2)
/// 上三角、member=Uint8List(n*n) 全矩阵（两表合计 5n²-4n B），加
/// norms/cents 各 4dn B；rowmax/rowarg ≤16n B 属忽略余量。
/// 输入向量属调用方，不计入本函数。
@visibleForTesting
int clusterMemoryBytes({
  required int docN,
  int screenN = 0,
  int visualN = 0,
  required int docD,
  int screenD = 0,
  int visualD = 0,
}) =>
    4 * docN * (docN - 1) + docN * docN + 8 * docD * docN +
    4 * screenN * (screenN - 1) + screenN * screenN + 8 * screenD * screenN +
    4 * visualN * (visualN - 1) + visualN * visualN + 8 * visualD * visualN;

class ClusterState {
  const ClusterState({
    this.running = false,
    this.nClusters = 0,
    this.named = 0,
    this.error,
    this.detail,
  });

  final bool running;
  final int nClusters;
  final int named;
  final String? error;

  /// 全量重聚的实时中文进度（云端路径的阶段文案；端上路径恒 null）。
  /// 当前无 lib/ui 消费者，留作即将上线的管线状态 UI 的进度钩子
  /// （如分类页状态栏读取 pipeline state 时展示 detail 文案）。
  final String? detail;
}

class ClusterController extends Notifier<ClusterState> {
  /// 云端分区通道的可注入入口（测试用；生产恒为 requestFcCluster）。
  /// clusterUrl 为空时本字段永不被读取——整段网络代码不可达。
  FcClusterRequest? fcRequestOverride;
  /// 测试可注入的端点（填了即视为已激活，避开编译期常量写死）。
  String? clusterUrlOverride;
  /// 测试注入的丢名账目写入器（生产=设备文档目录 JSONL）；写失败不阻断聚类。
  RadiusGateAuditLedger nameLossLedger = const RadiusGateAuditLedger();

  /// 设备强制预算拒绝缝：仅 kDebugMode 由 main.dart 的 debugCluster 分支赋值。
  /// 生产 release 恒 false；不改 recluster 公开签名。
  bool forceBudgetForTest = false;

  /// 重试钮先清错误再请求；不触碰 running（运行中状态条本就不显示）。
  void clearError() {
    if (state.error != null) state = ClusterState(running: state.running, nClusters: state.nClusters, named: state.named, detail: state.detail);
  }

  /// 三域阈值：文本域 0.62（J1 2026-09-27 降阈值：0.75 只聚"同一份
  /// 文档"，主题带 0.60-0.74 被切掉 = d 域 35 单张中 23 张的主因；
  /// 带分离：跨科目 0.28-0.36 vs 主题带 0.60-0.74 中间是空的，
  /// [0.61,0.62] 同拓扑平台，≤0.55 大团圆 blob。本地全链验证
  /// （聚类/命名/SO+flash 闸门/人工标注审计）见
  /// docs/internal-notes/plans/2026-09-27-doc-topic-clustering.md）、
  /// 视觉域 0.80。静态常量供 pipeline 增量指派同口径引用。
  static const double docMergeCos = 0.62;
  static const double visualMergeCos = 0.80;

  /// 本地档（egg 768 空间）标定值（2026-11-01，GT=云簇 Jaccard）：
  /// 768 余弦几何整体上移，云值 0.62/0.80 在本地合成 907/658/181 三大团
  /// （GT 匹配 11.9%）；0.88/0.92 → 70.6%（median 0.78）。仅 recluster
  /// 本地档使用；云端路径与增量指派恒用上面的云值。证据：
  /// .internal-notes/sdd/2026-10-28-local-mode-b4/t3/cluster-calibration-report.md
  static const double docMergeCosLocal = 0.88;
  static const double visualMergeCosLocal = 0.92;

  /// NN-cos 质检门（批①，2026-11-03，本地档）：后处理拆分质心滑移链式混题。
  /// gate=minSize 组合由 T1 sweep 实测确定（证据：t1-sweep.md）：
  /// visual gate=0.88, minSize=6; doc gate=0.84, minSize=6。
  /// 只走全量重聚路径，增量路径本批不接。
  static const double visualNnCosGateLocal = 0.88;
  static const int nnCosMinSizeLocalVisual = 6;
  static const double docNnCosGateLocal = 0.84;
  static const int nnCosMinSizeLocalDoc = 6;

  /// 会话内二次机会（S1b，2026-09-28，仅 c 实拍域）：同一拍摄会话
  /// （拍摄时间链 gap≤visualSessionGapMin 分钟）内 cos≥visualSessionCos
  /// 再并一次——修"同一事件视觉差异大（0.4~0.8）被 0.80 拆散"。
  /// 0.40→0.385 复标定（2026-09-28）：用户反例 0786（回归真值"壁纸"
  /// 家族）会话门 cos=0.394 差 0.006 未过；四候选对 cos=0.381/0.388/
  /// 0.394/0.396，取 0.385 恰收 0786+0800×0803（同展示）+
  /// 0559/0561×0560（同展会话；VLM 有异见，同会话≈同活动接受）；
  /// 0490（0.381，同会话空海面）留欠并。离线基线 250→179，零拆分。
  /// 数据与复核见 pending-backlog C 段 + exhibition/09_s1b0385_delta.jpg。
  /// **生产侧只走 MaaS（用户约束）；bryic 仅离线测试/复核用，勿引入 lib。**
  static const double visualSessionCos = 0.385;
  static const int visualSessionGapMin = 30;

  /// 防单链传导守卫（P1，2026-10-25）：合并前检查合并集内最差成对余弦，
  /// 低于 guardFloor 则阻断。guardFloor = (bestS > mergeCos ? mergeCos : sessionCos) - δ。
  /// 实证定值 δ=0.40（552真库：δ0.02-0.20全碎裂545组；0.40→356组、最大组44→12(-73%)）。
  /// 会话门合并的守卫阈值=session_cos-δ≈-0.015（实质不设防，正确——成员资格已约束）。
  static const double mergeGuardDelta = 0.40;

  @override
  ClusterState build() => const ClusterState();

  /// 全量三域聚类（重算）。簇名一律留空（naming 服务/VLM 补，2026-09-29
  /// 起不再预写 OCR 样本名——统一走命名链幂等门）。旧簇名不迁——域结构
  /// 变化，旧名跨域继承会张冠李戴（事件层名继承按成员集匹配，不受影响）。
  /// 全量三域聚类（重算）。true 仅表示分类完成；false 表示本轮真失败。
  Future<bool> recluster({ClusterFallback? onFallback}) async {
    // 重入无操作=未产生新失败，按完成计（不记失败、不重复回调）。
    if (state.running) return true;
    state = const ClusterState(running: true);
    debugPrint('[album-cluster] entry');
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final metas = db.photoMeta.listAll();
      final shaOfId = {for (final m in metas) m.id: m.sha256};
      final fullVecs = db.ocrFullVec.loadAll();
      final visVecs = db.visualVec.loadAll();

      final isLocal = await ActiveModePrefs.current() == ActiveMode.local;
      final docCos = isLocal ? docMergeCosLocal : docMergeCos;
      final visualCos = isLocal ? visualMergeCosLocal : visualMergeCos;

      final docIds = <String>[];
      final screenIds = <String>[];
      final visualIds = <String>[];
      var noVec = 0; // 域向量缺席（如 doc 无 ocr_full_vec）→ 留白不入簇：
      // 字图混入视觉聚类正是本架构要消灭的错分（早期实证），
      // 向量补齐后下轮自动归位。
      for (final m in metas) {
        switch (m.carrier) {
          case 'doc':
            if (fullVecs.containsKey(m.id)) {
              docIds.add(m.id);
            } else {
              noVec++;
            }
          case 'screen':
            if (visVecs.containsKey(m.id)) {
              screenIds.add(m.id);
            } else {
              noVec++;
            }
          default: // visual / lowconf / null（未判或非 td）
            if (visVecs.containsKey(m.id)) {
              visualIds.add(m.id);
            } else {
              noVec++;
            }
        }
      }

      // c 实拍域：会话链 id（无时间照片 null 不参与二次机会）。
      final timeOfId = {for (final m in metas) m.id: m.exifTime?.millisecondsSinceEpoch};

      // 云端分区通道：默认已配置（AppSecrets），空串仍可显式禁用整段网络代码；
      // 本地档硬门，永不尝试 FC。两者都不命中就走今日的原路径。
      final clusterUrl = clusterUrlOverride ?? AppConfig.fcClusterUrl;
      final useFc = !isLocal && clusterUrl.isNotEmpty;
      // 权威集合=dedup_merge skip map（成员→代表）；只读消费，不写任何表。
      // 读取失败也绝不阻断聚类；成员无对应维度向量静默跳过。
      var skipIds = const <String>{};
      if (useFc) {
        try {
          skipIds = db.dedupMerge.loadSkipMap().keys.toSet();
        } catch (e) {
          debugPrint('[album-cluster] preinline dedup skip-map 不可用');
        }
      }

      /// 该域被预内联的 skip-map 成员：id 同时满足「在 ids 内、有该域维度向量」。
      Map<String, Float32List> preinlineFor(
        List<String> ids,
        Map<String, Float32List> vecs,
        int dim,
        Set<String> preIds,
      ) {
        final inline = <String, Float32List>{};
        for (final id in ids) {
          final v = vecs[id];
          if (v != null && v.length == dim && skipIds.contains(id)) {
            inline[id] = v;
            preIds.add(id);
          }
        }
        return inline;
      }

      final preD = <String>{};
      final preS = <String>{};
      final preC = <String>{};
      final inlineD = useFc ? preinlineFor(docIds, fullVecs, 1024, preD) : null;
      final inlineS = useFc ? preinlineFor(screenIds, visVecs, 1152, preS) : null;
      final inlineC = useFc ? preinlineFor(visualIds, visVecs, 1152, preC) : null;
      if (useFc) {
        debugPrint('[album-cluster] preinline dedup=${preD.length + preS.length + preC.length}');
      }
      ClusterComputeResult? result;
      if (useFc) {
        final domains = <FcClusterDomain>[
          FcClusterDomain(
            prefix: 'd',
            ids: docIds,
            vecs: fullVecs,
            shas: [for (final id in docIds) shaOfId[id] ?? ''],
            inlineVectors: inlineD,
            preInlinedMemberIds: preD,
            dim: 1024,
            mergeCos: docCos,
            nnCosGate: docNnCosGateLocal,
            nnCosMinSize: nnCosMinSizeLocalDoc,
            mergeGuardDelta: mergeGuardDelta,
          ),
          FcClusterDomain(
            prefix: 's',
            ids: screenIds,
            vecs: visVecs,
            shas: [for (final id in screenIds) shaOfId[id] ?? ''],
            inlineVectors: inlineS,
            preInlinedMemberIds: preS,
            dim: 1152,
            mergeCos: visualCos,
            nnCosGate: visualNnCosGateLocal,
            nnCosMinSize: nnCosMinSizeLocalVisual,
            mergeGuardDelta: mergeGuardDelta,
          ),
          FcClusterDomain(
            prefix: 'c',
            ids: visualIds,
            vecs: visVecs,
            shas: [for (final id in visualIds) shaOfId[id] ?? ''],
            inlineVectors: inlineC,
            preInlinedMemberIds: preC,
            dim: 1152,
            mergeCos: visualCos,
            nnCosGate: visualNnCosGateLocal,
            nnCosMinSize: nnCosMinSizeLocalVisual,
            // 会话 id 由端上既有纯函数现算（时间不上传），c 域专属。
            sessionIds: buildSessionIds(
                ids: visualIds,
                timesMs: timeOfId,
                gapMin: visualSessionGapMin),
            sessionCos: visualSessionCos,
            sessionGapMin: visualSessionGapMin,
            mergeGuardDelta: mergeGuardDelta,
          ),
        ];
        try {
          state = ClusterState(running: true, detail: '上传向量中');
          final request = fcRequestOverride ?? requestFcCluster;
          final pending = request(
            url: clusterUrl,
            token: AppConfig.enrichToken,
            domains: domains,
          );
          state = ClusterState(running: true, detail: '云端计算中');
          final partitions = await pending;
          // 云端只回成员划分；派生量全部走下面与本机重聚共用的
          // _emitClusters 装配（规范化成员序后重算），不再信任服务端序。
          debugPrint('[album-cluster] 云端分区返回，开始重算派生量');
          state = ClusterState(running: true, detail: '重算派生量中');
          // 派生量重算含 prune（簇内 O(k²)），照 computeClusters 的既有
          // 锚也搬进 isolate，避免把刚修掉的 cluster 阶段 ANR 请回来。
          result = await Isolate.run(() => assembleFcClusterResult(
                partitions: partitions,
                domains: domains,
              ));
          state = ClusterState(running: true, detail: '落库中');
        } on FcPartitionException catch (e) {
          // 注入/直调装配绕过 parseFcClusterResponse 时，非法分区也按
          // FC 不可用处理，走下方唯一一次本机重聚。
          debugPrint('[album-cluster] 云端分区非法，改用本机重聚：$e');
          state = ClusterState(running: true, detail: '云端不可用，改用本机重聚');
          final info = classifyClusterFallback(e);
          onFallback?.call(info.code, info.category);
          result = null; // 单次回落，不重试 FC
        } catch (e) {
          debugPrint('[album-cluster] 云端重聚不可用，改用本机重聚：$e');
          state = ClusterState(running: true, detail: '云端不可用，改用本机重聚');
          final info = classifyClusterFallback(e);
          onFallback?.call(info.code, info.category);
          result = null; // 单次回落，不重试 FC
        }
      }

      // 预算闸只在云端未产出结果之后生效；云端成功路径零检查、零回调、
      // 零 state.error。超限不启动本机聚类、不写簇表、不记重聚完成。
      final modeText = isLocal
          ? '分类未完成：照片较多，本机暂时整理不了；可以切换到云端处理（照片会压缩后上传，需重新处理整库，建议在 Wi-Fi 下）'
          : '分类未完成：本机算力不足，云端暂不可用时会再试；持续失败需换小批量或稍后再试';
      final needBytes = clusterMemoryBytes(
        docN: docIds.length,
        screenN: screenIds.length,
        visualN: visualIds.length,
        docD: _dominantDim(fullVecs.values, 1024),
        screenD: _dominantDim(visVecs.values, 1152),
        visualD: _dominantDim(visVecs.values, 1152),
      );
      final forcedReject = kDebugMode && forceBudgetForTest;
      if (result == null &&
          (forcedReject || needBytes > AppConfig.kLocalClusterBudgetBytes)) {
        debugPrint('[album-cluster] budget-rejected need=$needBytes '
            'cap=${AppConfig.kLocalClusterBudgetBytes} forced=$forcedReject');
        state = ClusterState(running: false, error: modeText);
        onFallback?.call(0, '内存预算不足');
        return false;
      }

      // 2026-11-10 19:56 真机 ANR——cluster 阶段 269s main CPU（纯 Dart 余弦贪心），
      // 载体分流标签为残影；计算搬后台 isolate，落库留主线程；闭包内禁 db/SP/平台通道。
      // 2026-11-10 wave4——三域并行（computeClusters 内部 Future.wait 三 Isolate.run），
      // 主线程只负责加载和落库。云端未命中/失败时此段与今日逐位相同。
      debugPrint('[album-cluster] local-compute-start');
      try {
        result ??= await computeClusters(
          docIds: docIds,
          screenIds: screenIds,
          visualIds: visualIds,
          fullVecs: fullVecs,
          visVecs: visVecs,
          docCos: docCos,
          visualCos: visualCos,
          timeOfId: timeOfId,
        );
      } catch (e) {
        final info = classifyClusterFallback(e);
        debugPrint('[album-cluster] 本机计算失败：$e');
        state = ClusterState(running: false, error: modeText);
        onFallback?.call(info.code, info.category);
        return false;
      }

      // 丢名审计：DAO 每条未落名的 user 簇恰发一事件；先收齐事件再持久化
      // 账目（写失败不阻断），主线程按域聚合长度/reason 计数日志，零真实名。
      final nameLossEvents = <NameLossEvent>[];
      final runId = DateTime.now().microsecondsSinceEpoch.toString();
      db.clusterDao.replaceAll(result.rows, reps: result.reps,
          nameLossSink: nameLossEvents);
      if (nameLossEvents.isNotEmpty) {
        await nameLossLedger.appendAll(nameLossEvents, runId);
        for (final prefix in ['d', 's', 'c']) {
          final events = nameLossEvents.where((e) => e.prefix == prefix).toList();
          if (events.isEmpty) continue;
          final reasons = {for (final r in kNameLossReasons) r: 0};
          for (final e in events) {
            reasons[e.reason] = (reasons[e.reason] ?? 0) + 1;
          }
          final reasonStr = kNameLossReasons.map((r) => '$r:${reasons[r]}').join(',');
          debugPrint('[album-cluster-radius] name-loss prefix=$prefix '
              'losses=${events.length} reasons={$reasonStr}');
        }
      }
      // 半径门审计日志（四 int 从 isolate 经载体带出；isolate 内零日志）。
      final audits = result.radiusAudit;
      if (audits != null) {
        for (var i = 0; i < 3; i++) {
          final a = audits[i];
          if (a == null) continue;
          debugPrint('[album-cluster-radius] prefix=${'dsc'[i]} '
              'scanned=${a.scanned} split=${a.split} rounds=${a.rounds} '
              'residual=${a.residual}');
        }
        final scanned = audits.fold<int>(0, (n, a) => n + (a?.scanned ?? 0));
        final split = audits.fold<int>(0, (n, a) => n + (a?.split ?? 0));
        final rounds = audits.fold<int>(0, (n, a) => n + (a?.rounds ?? 0));
        final residual = audits.fold<int>(0, (n, a) => n + (a?.residual ?? 0));
        debugPrint('[album-cluster-radius] gate=on scanned=$scanned split=$split '
            'rounds=$rounds residual=$residual');
      } else {
        debugPrint('[album-cluster-radius] gate=off（空域无半径门审计）');
      }
      final n = db.clusterDao.count();
      state = ClusterState(running: false, nClusters: n);
      debugPrint('[album-cluster] 三域 doc=${result.nClusters[0]} '
          'screen=${result.nClusters[1]} visual=${result.nClusters[2]}'
          '（单张簇 ${result.nSingles[0]}/${result.nSingles[1]}/${result.nSingles[2]}）'
          '${noVec > 0 ? ' 域向量缺席 $noVec 张留白' : ''}');
      return true;
    } catch (e) {
      // 外层 catch 只给通用文案；算力不足仅用于预算门与本机计算失败。
      state = ClusterState(running: false, error: '内部错误，请重试');
      onFallback?.call(0, '内部错误');
      debugPrint('[album-cluster] error $e');
      return false;
    }
  }
}

/// 预算用的向量维度：取域内首个非空向量长度；空域用标定缺省值。
int _dominantDim(Iterable<Float32List> values, int fallback) {
  for (final v in values) {
    if (v.isNotEmpty) return v.length;
  }
  return fallback;
}

class ClusterComputeResult {
  const ClusterComputeResult({
    required this.rows,
    required this.reps,
    required this.nClusters,
    required this.nSingles,
    this.radiusAudit,
  });

  final List<(ClusterRow, Float32List, List<(String, double)>)> rows;
  final Map<String, String> reps;
  final List<int> nClusters;
  final List<int> nSingles;
  /// 三域半径门审计；空域对应项为 null，isolate 内零日志。
  final List<RadiusGateAudit?>? radiusAudit;
}

/// 单域编排结果（质心合并 + prune + 编号）。
class DomainEmitResult {
  const DomainEmitResult({
    required this.rows,
    required this.reps,
    required this.nClusters,
    required this.nSingles,
    this.radiusAudit,
  });

  final List<(ClusterRow, Float32List, List<(String, double)>)> rows;
  final Map<String, String> reps;
  final int nClusters;
  final int nSingles;
  /// 本域半径门审计；空域为 null。
  final RadiusGateAudit? radiusAudit;
}

/// 云端预分区（非空时跳过本地 O(n²) 贪心，其余步骤全走本函数既有实现）。
/// 每条 = 一簇成员 id 列表；服务端簇号只用于校验，不落库。
typedef DomainPartition = List<List<String>>;

/// 单域纯计算：质心合并 → prune → 编号。
/// 无 db/SP/平台通道，所有输入可序列化，供 Isolate.run 调用。
@visibleForTesting
DomainEmitResult computeDomainEmit({
  required String prefix,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required double mergeCos,
  required double nnCosGate,
  required int nnCosMinSize,
  List<int?>? sessionIds,
}) {
  if (ids.isEmpty) {
    return DomainEmitResult(
        rows: [], reps: {}, nClusters: 0, nSingles: 0, radiusAudit: null);
  }

  final out = centroidCluster(
    ids: ids,
    vectors: [for (final id in ids) vecs[id]!],
    mergeCos: mergeCos,
    sessionIds: sessionIds,
    sessionCos: sessionIds != null ? ClusterController.visualSessionCos : null,
    mergeGuardDelta: ClusterController.mergeGuardDelta,
  );

  // 本机与 FC 两路同一道后置半径门（T1 常量），审计随结果载体带出 isolate。
  final maxRadius = switch (prefix) {
    'd' => kDocMaxRadius,
    's' => kScreenMaxRadius,
    'c' => kVisualMaxRadius,
    _ => throw ArgumentError('未知聚类域前缀：$prefix'),
  };
  final gated = applyRadiusGateAudited(
    clusters: out,
    vectors: vecs,
    sessionIds: {for (var i = 0; i < ids.length; i++) ids[i]: sessionIds?[i]},
    mergeCos: mergeCos,
    maxRadius: maxRadius,
    sessionCos: sessionIds != null ? ClusterController.visualSessionCos : null,
    mergeGuardDelta: ClusterController.mergeGuardDelta,
  );

  return _emitClusters(
    prefix: prefix,
    ids: ids,
    vecs: vecs,
    clusters: gated.clusters,
    nnCosGate: nnCosGate,
    nnCosMinSize: nnCosMinSize,
    radiusAudit: gated.audit,
  );
}

DomainEmitResult _emitClusters({
  required String prefix,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required List<DomainCluster> clusters,
  required double nnCosGate,
  required int nnCosMinSize,
  RadiusGateAudit? radiusAudit,
}) {
  // 唯一同源装配：成员序先规范化为输入 ids 下标升序。float32 逐次累加
  // 对成员序敏感，端上贪心合并序与服务端分区序并不相同；本机与 FC 两路
  // 都在此规范化，质心/代表/memberCos 才可能逐位一致。
  final order = <String, int>{for (var i = 0; i < ids.length; i++) ids[i]: i};
  final canonical = [
    for (final c in clusters)
      DomainCluster(
        clusterId: c.clusterId,
        members: List<String>.from(c.members)
          ..sort((a, b) => order[a]!.compareTo(order[b]!)),
        centroid: Float32List(0), // 占位：全部派生量由本函数重算
        repPhotoId: null,
      )
  ];

  // NN-cos 质检门（本地档 only）；prune 保留的簇与新单张簇都按规范化
  // 成员序重算，故不沿用贪心/服务端的派生量。
  var out = pruneDriftedDomainClusters(
    ids: ids,
    vectors: [for (final id in ids) vecs[id]!],
    clusters: canonical,
    gate: nnCosGate,
    minSize: nnCosMinSize,
  );

  // 按编号重排（prune 可能打乱顺序）
  out.sort((a, b) {
    // 原簇保持 clusterId，新单张簇（__pruned__）排后面
    if (a.clusterId.startsWith('__')) return 1;
    if (b.clusterId.startsWith('__')) return -1;
    return a.clusterId.compareTo(b.clusterId);
  });

  final rows = <(ClusterRow, Float32List, List<(String, double)>)>[];
  final reps = <String, String>{};
  var nClusters = 0;
  var nSingles = 0;

  for (var i = 0; i < out.length; i++) {
    final c = out[i];
    final cid = '$prefix${(i + 1).toString().padLeft(4, '0')}';
    nClusters++;
    if (c.members.length == 1) nSingles++;
    // 与 centroidCluster 同一口径：成员均值用 float32 逐次累加（规范化
    // 成员序），除法后归一；代表/memberCos 用唯一同源装配的派生量助手。
    final membersAsVecs = [for (final pid in c.members) vecs[pid]!];
    final cent = _derivedCentroid(membersAsVecs);
    var rep = c.members.first;
    var repCos = _derivedDot(vecs[rep]!, cent);
    for (final pid in c.members.skip(1)) {
      final s = _derivedDot(vecs[pid]!, cent);
      if (s > repCos) {
        repCos = s;
        rep = pid;
      }
    }
    // 逐簇指纹真值源=照片侧模型常量（非 ocr_full_vec，后者无 model 列）：
    // v16/v17/v21 换模靠清向量派生表 + 管线重 derive，本指纹把该约定
    // 固化为可检测的配置签名，维度取实际向量长度（R6 指纹真值口径）。
    final fp = c.members.isEmpty
        ? ''
        : prefix == 'd'
            ? '${AppConfig.textEmbModel}|d|${vecs[c.members.first]!.length}'
            : '${AppConfig.embeddingModel}|$prefix|${vecs[c.members.first]!.length}';
    rows.add((
      ClusterRow(
          clusterId: cid, size: c.members.length, named: 0, embedFp: fp),
      cent,
      [for (final pid in c.members) (pid, _derivedDot(vecs[pid]!, cent))],
    ));
    reps[cid] = rep;
  }

  return DomainEmitResult(
      rows: rows,
      reps: reps,
      nClusters: nClusters,
      nSingles: nSingles,
      radiusAudit: radiusAudit);
}

/// 纯计算函数：三域聚类编排（质心合并 + prune + 编号）。
/// 2026-11-10 wave4——三域独立无共享，串行->并行 Future.wait 三 Isolate.run，
/// 墙钟=最长域；结果拼装序 d->s->c 不变。
@visibleForTesting
Future<ClusterComputeResult> computeClusters({
  required List<String> docIds,
  required List<String> screenIds,
  required List<String> visualIds,
  required Map<String, Float32List> fullVecs,
  required Map<String, Float32List> visVecs,
  required double docCos,
  required double visualCos,
  required Map<String, int?> timeOfId,
}) async {
  // 2026-11-10 wave4——三域并行：每域独立 Isolate.run，Future.wait 等全部完成。
  // 任一域抛异常→Future.wait 抛第一个异常→recluster() catch 捕获→ClusterState(error)。
  // 内存诚实：三 isolate 各收本域向量副本（c 域 ~1500×1152 Float32 ~7MB；d 域 ocr 768 维；s 域 visVecs 子集）。
  final futures = <Future<DomainEmitResult>>[
    Isolate.run(() => computeDomainEmit(
          prefix: 'd',
          ids: docIds,
          vecs: fullVecs,
          mergeCos: docCos,
          nnCosGate: ClusterController.docNnCosGateLocal,
          nnCosMinSize: ClusterController.nnCosMinSizeLocalDoc,
        )),
    Isolate.run(() => computeDomainEmit(
          prefix: 's',
          ids: screenIds,
          vecs: visVecs,
          mergeCos: visualCos,
          nnCosGate: ClusterController.visualNnCosGateLocal,
          nnCosMinSize: ClusterController.nnCosMinSizeLocalVisual,
        )),
    Isolate.run(() => computeDomainEmit(
          prefix: 'c',
          ids: visualIds,
          vecs: visVecs,
          mergeCos: visualCos,
          nnCosGate: ClusterController.visualNnCosGateLocal,
          nnCosMinSize: ClusterController.nnCosMinSizeLocalVisual,
          sessionIds: buildSessionIds(
              ids: visualIds, timesMs: timeOfId, gapMin: ClusterController.visualSessionGapMin),
        )),
  ];

  final results = await Future.wait(futures);
  final dResult = results[0];
  final sResult = results[1];
  final cResult = results[2];

  // 拼装序 d->s->c 不变（与旧串行版逐位一致）
  final rows = <(ClusterRow, Float32List, List<(String, double)>)>[
    ...dResult.rows,
    ...sResult.rows,
    ...cResult.rows,
  ];
  final reps = <String, String>{
    ...dResult.reps,
    ...sResult.reps,
    ...cResult.reps,
  };
  final nClusters = [dResult.nClusters, sResult.nClusters, cResult.nClusters];
  final nSingles = [dResult.nSingles, sResult.nSingles, cResult.nSingles];

  return ClusterComputeResult(
    rows: rows,
    reps: reps,
    nClusters: nClusters,
    nSingles: nSingles,
    radiusAudit: [dResult.radiusAudit, sResult.radiusAudit, cResult.radiusAudit],
  );
}

/// 云端分区 → DomainCluster：只做形状转换，派生量全部留占位；
/// 随后与本机贪心分区一起走同一个 [_emitClusters] 装配，按规范化成员序
/// 重算质心/代表/memberCos。服务端簇号只用于校验，不落库。
List<DomainCluster> _clustersFromPartition(
  DomainPartition partition,
  List<String> ids,
) {
  final domain = ids.toSet();
  final seen = <String>{};
  for (final members in partition) {
    if (members.isEmpty) {
      throw const FcPartitionException('云端分区含空簇');
    }
    for (final id in members) {
      if (!domain.contains(id)) {
        throw FcPartitionException('云端分区含域外成员：$id');
      }
      if (!seen.add(id)) {
        throw FcPartitionException('云端分区含重复成员：$id');
      }
    }
  }
  if (!seen.containsAll(domain)) {
    throw const FcPartitionException('云端分区漏掉域内成员');
  }
  final order = <String, int>{for (var i = 0; i < ids.length; i++) ids[i]: i};
  // 还原 centroidCluster 的输出序（size 降序、并列按首成员输入序），
  // 簇号也照它编 '0','1',…——这样后续的 prune/排序/编号与本机重聚
  // 走完全相同的次序。成员序由 _emitClusters 统一规范化。
  // 空簇/域外成员/漏成员已由上面的 seam 守卫挡住，这里不再用 ! 吃非法输入。
  final sorted = List<List<String>>.from(partition)
    ..sort((a, b) {
      final c = b.length.compareTo(a.length);
      return c != 0
          ? c
          : (order[a.first] ?? 0).compareTo(order[b.first] ?? 0);
    });
  return [
    for (var i = 0; i < sorted.length; i++)
      DomainCluster(
        clusterId: i.toString(),
        members: sorted[i],
        centroid: Float32List(0),
        repPhotoId: null,
      )
  ];
}

/// 唯一同源装配的派生量助手：归一/点积口径与 centroidCluster 的
/// _normalize + dot 一致（含 float32 归一后再累加），无分区侧平行副本。
double _derivedDot(Float32List v, Float32List cent) {
  final unit = _unit(v);
  var s = 0.0;
  for (var i = 0; i < unit.length; i++) {
    s += unit[i] * cent[i];
  }
  return s;
}

/// 成员均值（float32 逐次累加+除法）→ 归一化。规范化成员序由
/// _emitClusters 保证，本机/云端两路累加序相同。
Float32List _derivedCentroid(List<Float32List> vs) {
  final c = Float32List(vs.first.length);
  for (final v in vs) {
    for (var i = 0; i < c.length; i++) {
      c[i] += v[i];
    }
  }
  for (var i = 0; i < c.length; i++) {
    c[i] /= vs.length;
  }
  return _unit(c);
}

/// 单向量归一（零范数返零向量），只服务上面唯一同源装配。
Float32List _unit(Float32List v) {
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

/// 云端预分区版：跳过本地 O(n²) 贪心，其余步骤与 [computeDomainEmit]
/// 共用同一段纯函数（规范化/prune/编号/质心/代表/memberCos 逐位同源）。
DomainEmitResult computeDomainEmitFromPartition({
  required String prefix,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required double nnCosGate,
  required int nnCosMinSize,
  required double mergeCos,
  required List<int?>? sessionIds,
  required double maxRadius,
  required DomainPartition partition,
}) {
  if (ids.isEmpty) {
    return DomainEmitResult(
        rows: const [], reps: const {}, nClusters: 0, nSingles: 0,
        radiusAudit: null);
  }
  for (final id in ids) {
    if (!vecs.containsKey(id)) {
      throw FcPartitionException('云端分区缺少向量：$id');
    }
  }
  final partitionClusters = _clustersFromPartition(partition, ids);
  // T5 已接门：不信任服务端质心（空质心占位会让每成员 cos=0），按上传
  // vecs 现算质心后过同一道门；T6 只把审计载体带出，不重复叠门。
  final gated = applyRadiusGateAudited(
    clusters: [
      for (final c in partitionClusters)
        DomainCluster(
          clusterId: c.clusterId,
          members: c.members,
          centroid: _derivedCentroid(
            [for (final id in c.members) vecs[id]!],
          ),
          repPhotoId: c.repPhotoId,
        )
    ],
    vectors: vecs,
    sessionIds: {for (var i = 0; i < ids.length; i++) ids[i]: sessionIds?[i]},
    mergeCos: mergeCos,
    maxRadius: maxRadius,
    sessionCos: sessionIds != null ? ClusterController.visualSessionCos : null,
    mergeGuardDelta: ClusterController.mergeGuardDelta,
  );

  return _emitClusters(
    prefix: prefix,
    ids: ids,
    vecs: vecs,
    clusters: gated.clusters,
    nnCosGate: nnCosGate,
    nnCosMinSize: nnCosMinSize,
    radiusAudit: gated.audit,
  );
}


final clusterControllerProvider =
    NotifierProvider<ClusterController, ClusterState>(ClusterController.new);
