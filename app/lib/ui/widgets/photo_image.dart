/// 通用缩略图组件：帧到达交叉淡入 + 内存缓存尺寸 + 可选圆角。
///
/// 解码间隙由底层色块垫底；内存缓存命中（同步帧）直接出图不闪
/// （占位仅首帧解码间隙可见）。[borderRadius]=null 不裁剪（全出血场景）。
/// 文件缺失或解码失败返回 [fallback]（默认占位图标块）。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import '../motion.dart';

/// [path] 缩略图路径；[cacheWidth] 解码目标宽（网格 256 / 详情全宽）；
/// [borderRadius] 圆角半径（AppRadius 档），null=直角。
/// 文件缺失或解码失败显示 [fallback]（默认占位图标块）。
class PhotoImage extends StatelessWidget {
  const PhotoImage({
    super.key,
    required this.path,
    this.cacheWidth = 256,
    this.fit = BoxFit.cover,
    this.fallback,
    this.borderRadius,
  });

  final String? path;
  final int cacheWidth;
  final BoxFit fit;
  final Widget? fallback;
  final double? borderRadius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final placeholder = fallback ??
        ColoredBox(
          color: scheme.surfaceContainerHighest,
          child: Icon(Icons.image_outlined,
              size: 22, color: scheme.onSurfaceVariant),
        );

    // null path：直接返回占位
    if (path == null) {
      return borderRadius == null
          ? placeholder
          : ClipRRect(
              borderRadius: BorderRadius.circular(borderRadius!),
              child: placeholder,
            );
    }

    // 文件路径：依赖 Image.file 的 errorBuilder
    final content = Stack(fit: StackFit.expand, children: [
      ColoredBox(color: scheme.surfaceContainerHighest),
      Image.file(
        File(path!),
        fit: fit,
        cacheWidth: cacheWidth,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (wasSynchronouslyLoaded) return child;
          return AnimatedOpacity(
            opacity: frame == null ? 0 : 1,
            duration: kMotionStandard,
            curve: Curves.easeOut,
            child: child,
          );
        },
        errorBuilder: (_, _, _) => placeholder,
      ),
    ]);

    if (borderRadius == null) return content;
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius!),
      child: content,
    );
  }
}