/// 骨架屏：网格版 + 卡片列表版，罩 [Shimmer] 扫光。
/// 形状即内容——卡片骨架按事件/簇卡布局画（标题条+pill 条+缩略方块）。
library;

import 'package:flutter/material.dart';

import '../motion.dart';

/// 网格骨架（相册 4 列 / 搜索结果 3 列）。
class SkeletonGrid extends StatelessWidget {
  const SkeletonGrid({
    super.key,
    this.crossAxisCount = 4,
    this.itemCount = 32,
    this.padding = const EdgeInsets.all(2),
  });

  final int crossAxisCount;
  final int itemCount;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Shimmer(
      child: GridView.builder(
        padding: padding,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: crossAxisCount,
          mainAxisSpacing: 2,
          crossAxisSpacing: 2,
        ),
        itemCount: itemCount,
        itemBuilder: (_, _) =>
            ColoredBox(color: scheme.surfaceContainerHighest),
      ),
    );
  }
}

/// 卡片列表骨架（事件/簇视图加载态）。
class SkeletonCardList extends StatelessWidget {
  const SkeletonCardList({super.key, this.count = 7});

  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final block = scheme.surfaceContainerHighest;
    Widget bar(double w, double h, [double r = 6]) => Container(
          width: w,
          height: h,
          decoration: BoxDecoration(
            color: block,
            borderRadius: BorderRadius.circular(r),
          ),
        );
    return Shimmer(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        children: [
          for (var i = 0; i < count; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: SizedBox(
                height: 88,
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          bar(150, 16, 8),
                          const SizedBox(height: 10),
                          bar(70, 12),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    bar(60, 60, 10),
                    const SizedBox(width: 6),
                    bar(60, 60, 10),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
