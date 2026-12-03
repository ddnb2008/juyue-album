import 'package:flutter/material.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/ui/tokens.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';
import 'package:juyue_album/ui/widgets/video_badge.dart';

/// 图片行 widget（助手页 ImagesRow entry 的渲染层）。
///
/// 横向滚动缩略图列表，支持：
/// - 点击进入详情页
/// - 返回后保持滚动位置（通过 ScrollController.keepScrollOffset）
/// - 多实例独立滚动位（每个实例有独立控制器）
class ImagesRowWidget extends StatefulWidget {
  const ImagesRowWidget({
    super.key,
    required this.photoIds,
    required this.db,
    required this.onTap,
  });

  final List<String> photoIds;
  final AppDatabase db;
  /// 点击回调：(photoId, 全部ids, 当前索引)
  final void Function(String id, List<String> ids, int index) onTap;

  @override
  State<ImagesRowWidget> createState() => _ImagesRowWidgetState();
}

/// T4 左缘淡出移除：0~95% 全显（首张缩略图不裁切），右缘 5% 淡出=滚动提示。
const LinearGradient kImagesRowMaskGradient = LinearGradient(
  begin: Alignment.centerLeft,
  end: Alignment.centerRight,
  colors: [Colors.black, Colors.transparent],
  stops: [0.95, 1.0],
);

class _ImagesRowWidgetState extends State<ImagesRowWidget> {
  late final ScrollController _scrollController;

  @override
  void initState() {
    super.initState();
    // keepScrollOffset=true（默认）确保返回后恢复滚动位置
    _scrollController = ScrollController();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      shaderCallback: (Rect bounds) {
        return kImagesRowMaskGradient.createShader(bounds);
      },
      blendMode: BlendMode.dstIn,
      child: SizedBox(
        height: 104,
        child: ListView(
          controller: _scrollController,
          scrollDirection: Axis.horizontal,
          children: [
            for (var i = 0; i < widget.photoIds.length; i++)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Semantics(
                  label: '第 ${i + 1} 张照片，点击查看',
                  button: true,
                  child: _buildTile(widget.photoIds[i]),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTile(String id) {
    final meta = widget.db.photoMeta.findById(id);
    return GestureDetector(
      onTap: () => widget.onTap(id, widget.photoIds, widget.photoIds.indexOf(id)),
      child: SizedBox(
        width: 104,
        height: 104,
        child: Stack(
          fit: StackFit.expand,
          children: [
            PhotoImage(
              path: meta?.thumbPath,
              cacheWidth: 128,
              borderRadius: AppRadius.xs,
            ),
            // Task 4 视频标识：中央播放钮 + 左下角时长药丸
            if (meta != null)
              VideoBadge(kind: meta.kind, durationMs: meta.durationMs),
          ],
        ),
      ),
    );
  }
}
