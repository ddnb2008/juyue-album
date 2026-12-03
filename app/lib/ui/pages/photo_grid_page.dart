/// 通用照片网格页（批次四 T19）：浏览 / 清理复核双模式。
/// 浏览：只读网格，点缩略图进顶层 photoView 详情；复核：默认全选、可勾选、
/// 右上全选切换、底部确认条软删选中子集（写路走调用方回调）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:go_router/go_router.dart';

import '../../features/scan/album_layout.dart';
import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../widgets/photo_detail_context.dart';
import '../widgets/photo_image.dart';

enum PhotoGridMode { browse, review }

/// `photoGrid` 路由参数（`context.pushNamed('photoGrid', extra: …)`）。
/// extra 携带会话内回调 → 本路由不可深链/恢复，属预期（会话内复核操作）。
class PhotoGridArgs {
  const PhotoGridArgs({
    required this.title,
    required this.photoIds,
    required this.mode,
    this.onConfirmDelete,
    this.onSelectionChanged,
    this.initialSelectedIds,
  });
  final String title;
  final List<String> photoIds;
  final PhotoGridMode mode;
  final void Function(List<String> selectedIds)? onConfirmDelete;

  /// 勾选集实时回传（网格内每次 toggle/全选触发；返回键不触发，
  /// 选择已在每次回调里落库，不依赖页面退出）。
  final void Function(List<String> selectedIds)? onSelectionChanged;

  /// 打开时的初始勾选（null=默认全选，复核惯例）。
  final List<String>? initialSelectedIds;
}

class PhotoGridPage extends ConsumerStatefulWidget {
  const PhotoGridPage({
    super.key,
    required this.title,
    required this.photoIds,
    required this.mode,
    this.onConfirmDelete,
    this.onSelectionChanged,
    this.initialSelectedIds,
  }) : assert(mode == PhotoGridMode.browse || onConfirmDelete != null,
            '复核模式必须提供 onConfirmDelete');

  final String title;
  final List<String> photoIds;
  final PhotoGridMode mode;
  final void Function(List<String> selectedIds)? onConfirmDelete;
  final void Function(List<String> selectedIds)? onSelectionChanged;
  final List<String>? initialSelectedIds;

  @override
  ConsumerState<PhotoGridPage> createState() => _PhotoGridPageState();
}

class _PhotoGridPageState extends ConsumerState<PhotoGridPage> {
  /// 复核模式默认全选（2026-10-06 拍板），或使用 initialSelectedIds 注入初值。
  late final Set<String> _selected = widget.mode == PhotoGridMode.review
      ? {...(widget.initialSelectedIds ?? widget.photoIds)}
      : <String>{};

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final review = widget.mode == PhotoGridMode.review;
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    final layout = ref.watch(albumLayoutProvider);

    // 瀑布流模式：MasonryGridView 虚拟化双列
    if (layout == AlbumLayout.staggered) {
      return Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: [
            if (review)
              TextButton(
                onPressed: _toggleAll,
                child: Text(_selected.length == widget.photoIds.length
                    ? '取消全选'
                    : '全选'),
              ),
          ],
        ),
        body: MasonryGridView.count(
          padding: const EdgeInsets.all(2),
          crossAxisCount: 2,
          mainAxisSpacing: 2,
          crossAxisSpacing: 3,
          itemCount: widget.photoIds.length,
          itemBuilder: (context, index) {
            final id = widget.photoIds[index];
            final meta = db?.photoMeta.findById(id);
            if (meta == null) return const SizedBox.shrink();
            return AspectRatio(
              aspectRatio: aspectOf(meta),
              child: _StaggeredCell(
                id: id,
                thumbPath: meta.thumbPath,
                review: review,
                selected: _selected.contains(id),
                onTap: review
                    ? () => setState(() {
                          if (!_selected.remove(id)) _selected.add(id);
                          widget.onSelectionChanged?.call(_selected.toList());
                        })
                    : () => context.pushNamed('photoView',
                        pathParameters: {'id': id},
                        extra: PhotoDetailContext(
                            ids: widget.photoIds, initialIndex: index)),
              ),
            );
          },
        ),
        bottomNavigationBar: review ? _buildBottomBar(scheme) : null,
      );
    }

    // 网格模式
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          if (review)
            TextButton(
              onPressed: _toggleAll,
              child: Text(_selected.length == widget.photoIds.length
                  ? '取消全选'
                  : '全选'),
            ),
        ],
      ),
      body: GridView.builder(
        padding: const EdgeInsets.all(2),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: layout.gridColumns ?? 3,
          mainAxisSpacing: 2,
          crossAxisSpacing: 2,
        ),
        itemCount: widget.photoIds.length,
        itemBuilder: (_, i) {
          final id = widget.photoIds[i];
          return GestureDetector(
            key: ValueKey('grid-cell-$id'),
            onTap: review
                ? () => setState(() {
                      if (!_selected.remove(id)) _selected.add(id);
                      widget.onSelectionChanged?.call(_selected.toList());
                    })
                : () => context.pushNamed('photoView',
                    pathParameters: {'id': id},
                    // R2-3：browse 入口附网格列表上下文，左右滑在本网格内循环。
                    extra: PhotoDetailContext(
                        ids: widget.photoIds, initialIndex: i)),
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(
                  color: review && _selected.contains(id)
                      ? scheme.error
                      : Colors.transparent,
                  width: 2,
                ),
              ),
              // findById 同步点查：直接喂 PhotoImage，无 FutureBuilder 必要。
              child: PhotoImage(
                  path: db?.photoMeta.findById(id)?.thumbPath,
                  cacheWidth: 256),
            ),
          );
        },
      ),
      bottomNavigationBar: review ? _buildBottomBar(scheme) : null,
    );
  }

  Widget _buildBottomBar(ColorScheme scheme) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        child: Row(children: [
          Text('已选 ${_selected.length}/${widget.photoIds.length} 张'),
          const Spacer(),
          FilledButton(
            onPressed: _selected.isEmpty
                ? null
                : () {
                    widget.onConfirmDelete!(_selected.toList());
                    context.pop();
                  },
            child: Text('软删 ${_selected.length} 张（可恢复）'),
          ),
        ]),
      ),
    );
  }

  void _toggleAll() => setState(() {
        if (_selected.length == widget.photoIds.length) {
          _selected.clear();
        } else {
          _selected
            ..clear()
            ..addAll(widget.photoIds);
        }
        widget.onSelectionChanged?.call(_selected.toList());
      });
}

/// 瀑布流单元格（复核模式带勾选框）。
class _StaggeredCell extends StatelessWidget {
  const _StaggeredCell({
    required this.id,
    required this.thumbPath,
    required this.review,
    required this.selected,
    required this.onTap,
  });

  final String id;
  final String? thumbPath;
  final bool review;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      key: ValueKey('staggered-cell-$id'),
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(
            color: review && selected ? scheme.error : Colors.transparent,
            width: 2,
          ),
        ),
        child: PhotoImage(path: thumbPath, cacheWidth: 256),
      ),
    );
  }
}
