/// 动效令牌 + 基础动效组件：时长全局只有两档，别再散落魔法数。
library;

import 'package:flutter/material.dart';

/// 微交互（渐入、按压、chrome 切换）。
const Duration kMotionFast = Duration(milliseconds: 150);

/// 内容切换（视图/档位/加载→数据）。
const Duration kMotionStandard = Duration(milliseconds: 250);

/// 内容档位/视图切换：fade-through（旧淡出、新淡入，子组件满铺）。
/// 子组件必须带 key（KeyedSubtree）才会触发切换动画。
class FadeThroughSwitcher extends StatelessWidget {
  const FadeThroughSwitcher({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: kMotionStandard,
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      layoutBuilder: (current, previous) => Stack(
        fit: StackFit.expand,
        alignment: Alignment.center,
        children: [...previous, ?current],
      ),
      child: child,
    );
  }
}

/// 骨架扫光：罩在不透明骨架块上循环扫高光带。
/// srcATop 全覆盖替换颜色，块本身颜色不重要，形状即内容。
class Shimmer extends StatefulWidget {
  const Shimmer({super.key, required this.child});

  final Widget child;

  @override
  State<Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<Shimmer> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base = scheme.surfaceContainerHighest;
    final highlight = scheme.surface;
    return AnimatedBuilder(
      animation: _c,
      child: widget.child,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcATop,
        shaderCallback: (rect) {
          final band = rect.width * 0.7;
          final left = -band + (rect.width + band * 2) * _c.value;
          return LinearGradient(
            colors: [base, highlight, base],
            stops: const [0.42, 0.5, 0.58],
          ).createShader(Rect.fromLTWH(left, 0, band, rect.height));
        },
        child: child,
      ),
    );
  }
}

/// Tab 切换淡入：[index] 变化时 child 从 0 淡到 1（kMotionFast）。
/// child 恒为同一子树（不重挂载、无双实例），状态保持交给 child 自身；
/// 首帧不动画（冷启不被拖慢）。
class TabFade extends StatefulWidget {
  const TabFade({super.key, required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  State<TabFade> createState() => _TabFadeState();
}

class _TabFadeState extends State<TabFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: kMotionFast);

  @override
  void initState() {
    super.initState();
    _c.value = 1; // 首帧直接呈现
  }

  @override
  void didUpdateWidget(TabFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.index != oldWidget.index) _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FadeTransition(opacity: _c, child: widget.child);
}
