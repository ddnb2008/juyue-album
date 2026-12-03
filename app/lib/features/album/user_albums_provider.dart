import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../scan/ingest_controller.dart' show appDatabaseProvider, libraryVersionProvider;

/// 用户相册列表：(id, name, coverPath, count)
final userAlbumsProvider = FutureProvider<List<(String, String, String?, int)>>((ref) async {
  ref.watch(libraryVersionProvider); // 库变化时刷新
  final db = await ref.read(appDatabaseProvider.future);
  final albums = db.userAlbum.listAlbums();
  final result = <(String, String, String?, int)>[];
  for (final (id, name) in albums) {
    final photoIds = db.userAlbum.albumPhotoIds(id);
    if (photoIds.isEmpty) continue;
    final coverPath = db.photoMeta.thumbPathOfLive(photoIds.first);
    result.add((id, name, coverPath, photoIds.length));
  }
  return result;
});