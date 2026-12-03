/// 相册列表页（BatchC T6）：全屏显示用户相册网格，点击进详情，长按删除。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/album/user_albums_provider.dart';
import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../widgets/empty_state.dart';
import '../widgets/photo_image.dart';

class AlbumsListPage extends ConsumerWidget {
  const AlbumsListPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(userAlbumsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('我的相册')),
      body: albums.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) {
          // B5 U3（CRACK-b9empty）：裸异常不上屏，异常转 debugPrint 日志通道。
          debugPrint('[albums_list] 读取失败: $e');
          return Center(
            child: EmptyState(
              icon: Icons.error_outline,
              title: '读取失败',
              body: '数据暂时读不出来，请重试。',
              actionLabel: '重试',
              onAction: () => ref.invalidate(userAlbumsProvider),
            ),
          );
        },
        data: (list) {
          if (list.isEmpty) {
            return const EmptyState(
              icon: Icons.photo_album_outlined,
              title: '暂无相册',
              body: 'agent 整理后会自动创建',
            );
          }
          return GridView.builder(
            padding: const EdgeInsets.all(12),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
            ),
            itemCount: list.length,
            itemBuilder: (context, i) {
              final (id, name, coverPath, count) = list[i];
              return GestureDetector(
                onTap: () => context.push('/albums/$id'),
                onLongPress: () => _showDeleteDialog(context, ref, id, name),
                child: Card(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: coverPath != null
                            ? PhotoImage(path: coverPath, cacheWidth: 256)
                            : Container(color: Theme.of(context).colorScheme.surfaceContainerHigh),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(name, style: Theme.of(context).textTheme.bodyMedium),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                        child: Text('$count 张', style: Theme.of(context).textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _showDeleteDialog(BuildContext context, WidgetRef ref, String id, String name) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除相册'),
        content: Text('确定删除「$name」吗？照片不会被删除。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
        ],
      ),
    );
    if (confirm != true) return;
    final db = ref.read(appDatabaseProvider).valueOrNull;
    db?.userAlbum.deleteAlbum(id);
    ref.invalidate(userAlbumsProvider);
  }
}