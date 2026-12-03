/// 节头组件：竖条 + 标题 + 计数 pill（+可选图标）。
/// 统一此前 5 处手抄节头（相册月头/事件月头/大类节头/文字月头/旅行节头），
/// 计数样式统一为 primary 淡底 pill。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';
import 'section_check_state.dart';

/// 数字/中文混排拆分（U3 去 AI 味批）：数字 run 用 [numeralStyle]
/// （衬线数字档，字色不设、随父级继承），其余字符不另设样式、随父级走。
/// 返回值作为 `TextSpan(style: 父级档).children` 使用；纯函数供测试锚定。
List<TextSpan> numeralSpans(String text, TextStyle numeralStyle) {
  final spans = <TextSpan>[];
  var start = 0;
  for (final m in RegExp(r'\d+').allMatches(text)) {
    if (m.start > start) {
      spans.add(TextSpan(text: text.substring(start, m.start)));
    }
    spans.add(TextSpan(text: m.group(0), style: numeralStyle));
    start = m.end;
  }
  if (start < text.length) {
    spans.add(TextSpan(text: text.substring(start)));
  }
  return spans.isEmpty ? [TextSpan(text: text)] : spans;
}

/// 计数 pill：primary 10% 底 + primary 文字。dimmed 用于散图等弱化卡。
/// 数字 run 换 countNum 衬线档（U3），「张」等中文随 bodySmall 走。
class CountPill extends StatelessWidget {
  const CountPill(this.text, {super.key, this.dimmed = false});

  final String text;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: dimmed ? 0.04 : 0.1),
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Text.rich(
        TextSpan(
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
          children: numeralSpans(text, AppType.countNum),
        ),
      ),
    );
  }
}

/// 节头行：竖条 + [图标] + 标题 + [计数 pill]。不带外边距，调用方自定 padding。
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.title,
      {super.key, this.count, this.icon, this.serifDate = false});

  final String title;
  final int? count;
  final IconData? icon;

  /// 日头专用（U3）：标题里的数字 run 换 dateNum 衬线档，「月/日/周X」
  /// 等中文随标题槽走。默认 false，非日期节头照旧。
  final bool serifDate;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          width: 3,
          height: 18,
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(2), // 微装饰条，非令牌档
          ),
        ),
        const SizedBox(width: 8),
        if (icon != null) ...[
          Icon(icon, size: 18, color: scheme.primary),
          const SizedBox(width: 6),
        ],
        _buildTitle(context),
        if (count != null) ...[
          const SizedBox(width: 8),
          CountPill('$count 张'),
        ],
      ],
    );
  }

  Widget _buildTitle(BuildContext context) {
    final style = Theme.of(context)
        .textTheme
        .titleMedium
        ?.copyWith(fontWeight: FontWeight.w700);
    if (!serifDate) {
      return Text(
        title,
        // CJK 字距守卫（U2）：标题中文为主，移除负字距覆盖，
        // 字距随 titleMedium（≥ 0）走。
        style: style,
      );
    }
    // 日头（U3）：数字 run 走 dateNum 衬线档，中文段继承标题槽。
    return Text.rich(
      TextSpan(
        style: style,
        children: numeralSpans(title, AppType.dateNum),
      ),
    );
  }
}

/// 粘性月头 delegate：轻量 Google Photos 式标题（无装饰、淡色、左对齐）。
/// 选择模式下在左侧显示勾选图标。
class MonthHeaderDelegate extends SliverPersistentHeaderDelegate {
  MonthHeaderDelegate({
    required this.ym,
    this.count,
    this.selectionMode = false,
    this.checkState,
    this.onCheckTap,
  });

  final String ym;
  final int? count;
  final bool selectionMode;
  final SectionCheckState? checkState;
  final VoidCallback? onCheckTap;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    final scheme = Theme.of(context).colorScheme;
    // 月头数字段（U3）：'YYYY年MM月' → 'YYYY · M' 整段 monthNum 衬线大字
    // （月份去前导零）；「未知时间」等非月份标签走原 bodySmall。
    final ymMatch = RegExp(r'^(\d{4})年(\d{1,2})月$').firstMatch(ym);
    return SizedBox(
      height: maxExtent,
      child: Container(
        color: scheme.surface,
        // 垂直 padding 收零（B1 批）：此前 8+8 把内容压到 28 高，勾选钮
        // 叠 constraints 覆盖后触点只剩 ~20×20；现在内容占满 44 头高，
        // 勾选钮默认约束钳到 44×44 可触（视觉位置不变，alignment 居中）。
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
        alignment: Alignment.centerLeft,
        child: Row(
          children: [
            if (selectionMode && checkState != null)
              _buildCheckIcon(context, checkState!, onCheckTap),
            Tooltip(
              message: '选择整月照片',
              child: ymMatch == null
                  ? Text(
                      ym,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    )
                  : Text(
                      '${ymMatch.group(1)} · ${int.parse(ymMatch.group(2)!)}',
                      style: AppType.monthNum.copyWith(color: scheme.onSurface),
                    ),
            ),
            if (count != null) ...[
              const SizedBox(width: 8),
              Text.rich(
                TextSpan(
                  // 不再叠 alpha 0.7（B1 批）：onSurfaceVariant 已是弱化档，
                  // 再调暗在明色主题掉到 4.0:1 以下（bodySmall 属 normal text）。
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                  children: numeralSpans('$count 张', AppType.countNum),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCheckIcon(
      BuildContext context, SectionCheckState state, VoidCallback? onTap) {
    final scheme = Theme.of(context).colorScheme;
    final (:icon, :color) = sectionCheckIconColor(state, scheme);

    // 默认 IconButton 约束（B1 批）：删 padding:zero + constraints 覆盖——
    // 此前触点被压到 ~20×20；头部 44 高把默认 48 最小约束钳到 44×44，
    // 不溢出且触点达标。
    return IconButton(
      icon: Icon(icon, color: color, size: 20),
      onPressed: onTap,
    );
  }

  // 32→44（U3）：月头升 Fraunces 22 数字段；min 同步抬高——钉住滚动时
  // 高度恒定，不出现收窄段（防 22px 字在收窄态溢出）。
  @override
  double get maxExtent => 44;

  @override
  double get minExtent => 44;

  @override
  bool shouldRebuild(MonthHeaderDelegate oldDelegate) =>
      oldDelegate.ym != ym ||
      oldDelegate.count != count ||
      oldDelegate.selectionMode != selectionMode ||
      oldDelegate.checkState != checkState;
}
