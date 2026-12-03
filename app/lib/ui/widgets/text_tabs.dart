import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Google Photos 风格文字标签切换器。
///
/// 选中 = onSurface semibold + primary 短横线指示器（文字宽度，2.5dp）；
/// 未选 = onSurfaceVariant regular。无背景、无边框、无勾选图标。
class TextTabs<T> extends StatelessWidget {
  const TextTabs({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onSelected,
  });

  /// 标签列表：value 为枚举值，label 为中文文案。
  final List<({T value, String label})> tabs;
  final T selected;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final tab in tabs)
          _TextTab(
            label: tab.label,
            isSelected: tab.value == selected,
            selectedColor: scheme.onSurface,
            unselectedColor: scheme.onSurfaceVariant,
            indicatorColor: scheme.primary,
            onTap: () {
              if (tab.value != selected) {
                HapticFeedback.selectionClick();
                onSelected(tab.value);
              }
            },
          ),
      ],
    );
  }
}

class _TextTab extends StatelessWidget {
  const _TextTab({
    required this.label,
    required this.isSelected,
    required this.selectedColor,
    required this.unselectedColor,
    required this.indicatorColor,
    required this.onTap,
  });

  final String label;
  final bool isSelected;
  final Color selectedColor;
  final Color unselectedColor;
  final Color indicatorColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final textStyle = TextStyle(
      fontSize: 14,
      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
      color: isSelected ? selectedColor : unselectedColor,
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // IntrinsicWidth 让指示器精确对齐文字宽度
            IntrinsicWidth(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label, style: textStyle),
                  const SizedBox(height: 4),
                  if (isSelected)
                    Container(
                      height: 2.5,
                      decoration: BoxDecoration(
                        color: indicatorColor,
                        borderRadius: BorderRadius.circular(1.5),
                      ),
                    )
                  else
                    const SizedBox(height: 2.5),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
