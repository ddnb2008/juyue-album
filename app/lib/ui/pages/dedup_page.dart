/// M5 重复清理页：扫描报告 → 逐组确认软删（P0 dedup_scan 三层口径）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/db/app_database.dart';
import '../../features/dedup/dedup_controller.dart';
import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;
import '../tokens.dart';
import '../widgets/photo_image.dart';

// appDatabaseProvider 来自 app_database.dart（同文件导出）。

class DedupPage extends ConsumerStatefulWidget {
  const DedupPage({super.key});

  @override
  ConsumerState<DedupPage> createState() => _DedupPageState();
}

class _DedupPageState extends ConsumerState<DedupPage> {
  /// 组内选中待删（默认 = 组成员 - keep，P0 择优口径）。
  final Set<String> _selected = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(dedupControllerProvider.notifier).scan();
    });
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(dedupControllerProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('重复与相似')),
      body: switch (st.phase) {
        DedupPhase.idle || DedupPhase.scanning => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                const Text('正在扫描照片，完成后显示重复与相似结果'),
              ],
            ),
          ),
        DedupPhase.error => Center(child: Text('扫描失败：${st.error}')),
        DedupPhase.done => FutureBuilder<AppDatabase>(
            future: ref.watch(appDatabaseProvider.future),
            builder: (context, snap) => snap.hasData
                ? _buildReport(st, snap.data!)
                : const Center(child: CircularProgressIndicator()),
          ),
      },
      bottomNavigationBar: st.phase == DedupPhase.done && _selected.isNotEmpty
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: _confirmDelete,
                  child: Text('软删选中 ${_selected.length} 张（可恢复）'),
                ),
              ),
            )
          : null,
    );
  }

  Widget _buildReport(DedupState st, AppDatabase db) {
    final r = st.report!;
    if (r.dupGroups.isEmpty && r.simGroups.isEmpty) {
      return const Center(child: Text('未发现重复或高度相似的照片'));
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        for (final g in r.dupGroups)
          _groupCard(db, g.members, kind: '重复', keep: g.keep),
        for (final g in r.simGroups)
          _groupCard(db, g.members, kind: '相似'),
      ],
    );
  }

  Widget _groupCard(AppDatabase db, List<String> members,
      {required String kind, String? keep}) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.l),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.2),
          width: 0.5,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: kind == '重复'
                        ? scheme.errorContainer.withValues(alpha: 0.5)
                        : scheme.tertiaryContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                  ),
                  child: Text(kind,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: kind == '重复'
                                ? scheme.onErrorContainer
                                : scheme.onTertiaryContainer,
                            fontWeight: FontWeight.w600,
                          )),
                ),
                const SizedBox(width: 8),
                Text(
                  '${members.length} 张${keep != null ? ' · 建议保留最清晰 1 张' : ' · 同场景连拍'}',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final pid in members)
                  _thumb(db, pid, isKeep: pid == keep),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _thumb(AppDatabase db, String pid, {bool isKeep = false}) {
    final m = db.photoMeta.findById(pid);
    final tp = m?.thumbPath;
    final has = tp != null && File(tp).existsSync();
    final checked = _selected.contains(pid);
    return GestureDetector(
      onTap: () => setState(() {
        if (isKeep) return; // keep 不可选删
        checked ? _selected.remove(pid) : _selected.add(pid);
      }),
      child: Stack(
        children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              border: Border.all(
                color: isKeep
                    ? Colors.green
                    : checked
                        ? Theme.of(context).colorScheme.error
                        : Colors.transparent,
                width: 2.5,
              ),
              borderRadius: BorderRadius.circular(AppRadius.xs),
            ),
            child: has
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                    child: PhotoImage(path: tp, cacheWidth: 256, borderRadius: AppRadius.s),
                  )
                : const ColoredBox(color: Colors.black12),
          ),
          if (isKeep)
            Positioned(
              left: 4,
              top: 4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.green.withValues(alpha: 0.85),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                ),
                child: const Text('保留',
                    style: TextStyle(color: Colors.white, fontSize: 11)),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认软删'),
        content: Text('将 ${_selected.length} 张标记为已删除（数据库标记，文件不动，可恢复）。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    HapticFeedback.heavyImpact();
    await ref.read(dedupControllerProvider.notifier).softDelete(_selected.toList());
    // R2-5：软删落库后 bump 库版本——相册/分类网格即时刷新（recycle_bin
    // 同款页面级 bump；dedup_controller 不持 ref）。
    ref.read(libraryVersionProvider.notifier).bump();
    setState(_selected.clear);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('已软删（扫描页可重新扫描）'),
        action: SnackBarAction(
          label: '查看回收站',
          onPressed: () => context.pushNamed('trash'),
        ),
      ));
    }
  }
}
