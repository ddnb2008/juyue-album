/// 相册详情页（BatchC T7）：显示相册照片网格，按日期排序。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../widgets/empty_state.dart';
import 'photo_grid_page.dart';

class AlbumDetailPage extends ConsumerWidget {
  final String albumId;
  const AlbumDetailPage(this.albumId, {super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final album = ref.watch(albumDetailProvider(albumId));
    return album.when(
      loading: () =>
          Scaffold(appBar: AppBar(), body: const Center(child: CircularProgressIndicator())),
      error: (e, _) {
        // B5 U3（CRACK-b9empty）：裸异常不上屏，异常转 debugPrint 日志通道。
        debugPrint('[album_detail] 读取失败: $e');
        return Scaffold(
          appBar: AppBar(),
          body: Center(
            child: EmptyState(
              icon: Icons.error_outline,
              title: '读取失败',
              body: '数据暂时读不出来，请重试。',
              actionLabel: '重试',
              onAction: () => ref.invalidate(albumDetailProvider(albumId)),
            ),
          ),
        );
      },
      data: (data) {
        final (name, photoIds) = data;
        return PhotoGridPage(
          title: name,
          photoIds: photoIds,
          mode: PhotoGridMode.browse,
        );
      },
    );
  }
}

final albumDetailProvider =
    FutureProvider.family<(String, List<String>), String>((ref, albumId) async {
  final db = await ref.read(appDatabaseProvider.future);
  final name = db.userAlbum.albumNameById(albumId);
  final photoIds = db.userAlbum.albumPhotoIds(albumId);
  return (name ?? '未知相册', photoIds);
});