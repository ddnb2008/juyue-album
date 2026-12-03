/// M5 去重清理控制器：扫描（纯本地）→ 报告 → 用户确认后软删。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/app_database.dart';
import '../scan/ingest_controller.dart' show appDatabaseProvider;
import 'dedup_service.dart';

enum DedupPhase { idle, scanning, done, error }

class DedupState {
  const DedupState({
    this.phase = DedupPhase.idle,
    this.progress = 0,
    this.report,
    this.deletedCount = 0,
    this.error,
  });

  final DedupPhase phase;
  final double progress;
  final DedupReport? report;
  final int deletedCount;
  final String? error;

  DedupState copyWith({DedupPhase? phase, double? progress, DedupReport? report, int? deletedCount, String? error}) =>
      DedupState(
        phase: phase ?? this.phase,
        progress: progress ?? this.progress,
        report: report ?? this.report,
        deletedCount: deletedCount ?? this.deletedCount,
        error: error,
      );
}

class DedupController extends Notifier<DedupState> {
  @override
  DedupState build() => const DedupState();

  Future<AppDatabase> get _db => ref.read(appDatabaseProvider.future);

  Future<void> scan() async {
    state = state.copyWith(phase: DedupPhase.scanning, progress: 0, report: null);
    try {
      final report = await dedupScan(await _db, force: true);
      state = state.copyWith(phase: DedupPhase.done, progress: 1, report: report);
      debugPrint(
          '[album-dedup] done 重复组=${report.dupGroups.length} 相似组=${report.simGroups.length}');
    } catch (e) {
      debugPrint('[album-dedup] fail: $e');
      state = state.copyWith(phase: DedupPhase.error, error: e.toString());
    }
  }

  /// 软删指定照片（UI 逐张确认后调用；keep 不在候选内）。
  Future<void> softDelete(List<String> photoIds) async {
    (await _db).photoMeta.markDeleted(photoIds);
    // B 镜补：修剪报告内受影响组（成员剔除已删 id、空组整组剔除、keep
    // 被删时按清晰度重选）——页面 watch 本 state，列表随软删即时刷新。
    state = state.copyWith(
      deletedCount: state.deletedCount + photoIds.length,
      report: _pruneDeletedFromReport(state.report, photoIds),
    );
    debugPrint('[album-dedup] 软删 ${photoIds.length} 张（累计 ${state.deletedCount}）');
  }
}

/// 软删后修剪报告（纯函数，单测锚点）：受影响组成员剔除已删 id、空组
/// 整组剔除；dup 组 keep 被删时按拉普拉斯方差重选；未触及组原样保留。
DedupReport? _pruneDeletedFromReport(
    DedupReport? report, List<String> photoIds) {
  if (report == null || photoIds.isEmpty) return report;
  final gone = photoIds.toSet();
  final dupGroups = <DupGroup>[];
  for (final g in report.dupGroups) {
    if (!g.members.any(gone.contains)) {
      dupGroups.add(g);
      continue;
    }
    final members = [for (final m in g.members) if (!gone.contains(m)) m];
    if (members.isEmpty) continue;
    final lapVars = <String, double>{
      for (final e in g.lapVars.entries)
        if (!gone.contains(e.key)) e.key: e.value,
    };
    final keep = gone.contains(g.keep)
        ? members.reduce((a, b) => (lapVars[b] ?? 0) > (lapVars[a] ?? 0) ? b : a)
        : g.keep;
    dupGroups.add(DupGroup(members: members, keep: keep, lapVars: lapVars));
  }
  final simGroups = <SimGroup>[];
  for (final g in report.simGroups) {
    if (!g.members.any(gone.contains)) {
      simGroups.add(g);
      continue;
    }
    final members = [for (final m in g.members) if (!gone.contains(m)) m];
    if (members.isEmpty) continue;
    simGroups.add(SimGroup(members: members, meanCos: g.meanCos));
  }
  return DedupReport(dupGroups: dupGroups, simGroups: simGroups);
}

final dedupControllerProvider =
    NotifierProvider<DedupController, DedupState>(DedupController.new);
