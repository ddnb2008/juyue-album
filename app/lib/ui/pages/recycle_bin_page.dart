/// 回收站：软删照片 30 天恢复窗口。恢复=回库；永久删除=App 内隐藏
/// （deleted=2 墓碑，媒体文件不受影响）；到期由 DB 打开时懒清除。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/photo_meta_dao.dart';
import '../../features/pipeline/face_service.dart';
import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;
import '../tokens.dart';
import '../widgets/empty_state.dart';
import '../widgets/photo_image.dart';

class RecycleBinPage extends ConsumerStatefulWidget {
  const RecycleBinPage({super.key});
  @override
  ConsumerState<RecycleBinPage> createState() => _RecycleBinPageState();
}

class _RecycleBinPageState extends ConsumerState<RecycleBinPage> {
  static const _window = Duration(days: 30);
  final _selected = <String>{};

  @override
  Widget build(BuildContext context) {
    final trashAsync = ref.watch(trashListProvider);
    final purged =
        ref.watch(purgedExpiredCountProvider).valueOrNull ?? 0;
    return Scaffold(
      appBar: AppBar(
        title: const Text('回收站'),
        actions: [
          if (_selected.isNotEmpty) ...[
            IconButton(
              onPressed: _hideForever,
              tooltip: '永久删除',
              icon: const Icon(Icons.delete_forever_outlined),
            ),
            IconButton(
              onPressed: _restore,
              tooltip: '恢复',
              icon: const Icon(Icons.restore),
            ),
          ],
        ],
      ),
      body: trashAsync.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) {
          // B5 U3（CRACK-b9empty）：裸异常不上屏，异常转 debugPrint 日志通道。
          debugPrint('[recycle_bin] 读取失败: $e');
          return Center(
            child: EmptyState(
              icon: Icons.error_outline,
              title: '读取失败',
              body: '数据暂时读不出来，请重试。',
              actionLabel: '重试',
              onAction: () => ref.invalidate(trashListProvider),
            ),
          );
        },
        data: (items) => items.isEmpty
            ? Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.delete_outline, size: 48),
                const SizedBox(height: 8),
                const Text('回收站是空的'),
                const Text('清理掉的照片会在这里保留 30 天',
                    style: TextStyle(color: Colors.grey)),
                if (purged > 0) ...[
                  const SizedBox(height: 8),
                  Text('超过 30 天的照片已被自动清理 $purged 张（不可恢复）',
                      style: const TextStyle(color: Colors.grey)),
                ],
              ]))
            : _buildList(context, items, purged),
      ),
    );
  }

  Widget _buildList(
      BuildContext context, List<DeletedPhoto> items, int purged) {
    final now = DateTime.now();
    return Column(children: [
      Padding(
        padding: const EdgeInsets.all(12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('共 ${items.length} 张 · 30 天后自动移除',
                    style: Theme.of(context).textTheme.bodySmall),
                if (purged > 0)
                  Text('超过 30 天的照片已被自动清理 $purged 张（不可恢复）',
                      style: Theme.of(context).textTheme.bodySmall),
              ]),
        ),
      ),
      Expanded(
        child: ListView.builder(
          itemCount: items.length,
          itemBuilder: (_, i) {
            final d = items[i];
            final daysLeft =
                _window.inDays - now.difference(d.deletedAt).inDays;
            void toggle() => setState(() => _selected.contains(d.id)
                ? _selected.remove(d.id)
                : _selected.add(d.id));
            return ListTile(
              onTap: toggle,
              leading: SizedBox(
                  width: 48,
                  height: 48,
                  child: PhotoImage(path: d.thumbPath, cacheWidth: 96, borderRadius: AppRadius.xs)),
              title: Text(d.fileName ?? d.id,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                  '${daysLeft > 0 ? '剩 $daysLeft 天' : '即将移除'} · ${_fmt(d.deletedAt)}'),
              trailing: Checkbox(
                value: _selected.contains(d.id),
                onChanged: (_) => toggle(),
              ),
            );
          },
        ),
      ),
      if (_selected.isNotEmpty)
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              OutlinedButton(
                onPressed: _hideForever,
                child: const Text('永久删除'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _restore,
                child: const Text('恢复'),
              ),
            ]),
          ),
        ),
    ]);
  }

  Future<void> _restore() async {
    final db = await ref.read(appDatabaseProvider.future);
    final n = db.photoMeta.restore(_selected.toList());
    ref.read(libraryVersionProvider.notifier).bump();
    ref.invalidate(trashListProvider);
    setState(_selected.clear);
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已恢复 $n 张照片')));
    }
  }

  Future<void> _hideForever() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('永久删除？'),
        content: const Text('这些照片将从本 App 中不再显示（原文件不受影响，仍保存在系统相册）。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认')),
        ],
      ),
    );
    if (ok != true) return;
    final db = await ref.read(appDatabaseProvider.future);
    final removed = db.photoMeta.hideForever(_selected.toList());
    if (removed > 0) {
      try {
        FaceService.deleteCropsFor(
            await FaceService.defaultFacesDir(), _selected.toSet());
      } catch (_) {
        // 清理尽力而为，不影响隐藏结果
      }
    }
    ref.invalidate(trashListProvider);
    setState(_selected.clear);
  }

  String _fmt(DateTime t) => '${t.month}月${t.day}日清理';
}

final trashListProvider =
    FutureProvider.autoDispose<List<DeletedPhoto>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.photoMeta.listDeleted();
});

/// 30 天到期自动清理墓碑计数（B5 CRACK-m1purge 披露行）。N=0 时 UI 不显示；
/// 随 libraryVersion 刷新，与列表口径一致。
final purgedExpiredCountProvider = FutureProvider.autoDispose<int>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.photoMeta.countPurgedExpired();
});
