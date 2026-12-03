import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/album/user_albums_provider.dart';
import '../pages/album_page.dart' show clearAlbumSelection;
import 'photo_image.dart';

/// 相册页顶部横滑条：显示用户相册缩略图+名称+张数，末尾「查看全部 →」
class AlbumsStrip extends ConsumerWidget {
  const AlbumsStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(userAlbumsProvider);
    return albums.when(
      skipLoadingOnReload: true,
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (list) {
        if (list.isEmpty) return const SizedBox.shrink();
        return SizedBox(
          height: 140,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: list.length + 1, // +1 for "查看全部"
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (context, i) {
              if (i == list.length) {
                return TextButton(
                  onPressed: () {
                    // T6 修环：相册页选择态下横滑条仍可见，此出口绕开底栏 _go；
                    // 不清会在返回后出现「已选 N 张」残留、点图只切勾选。
                    clearAlbumSelection(ref);
                    context.push('/albums');
                  },
                  child: const Text('查看全部 →'),
                );
              }
              final album = list[i];
              return _AlbumCard(album: album);
            },
          ),
        );
      },
    );
  }
}

class _AlbumCard extends ConsumerWidget {
  final (String, String, String?, int) album; // (id, name, coverPath, count)

  const _AlbumCard({required this.album});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (id, name, coverPath, count) = album;

    return Card(
      child: InkWell(
        onTap: () {
          // 同上：相册卡片也是选择态下可达的分支内出口。
          clearAlbumSelection(ref);
          context.push('/albums/$id');
        },
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: 140,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                  child: coverPath != null
                      ? PhotoImage(path: coverPath, cacheWidth: 256)
                      : Container(
                          color: Theme.of(context).colorScheme.surfaceContainerHigh,
                          child: Icon(
                            Icons.photo_album_outlined,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  name,
                  style: Theme.of(context).textTheme.bodyMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: Text(
                  '$count 张',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}