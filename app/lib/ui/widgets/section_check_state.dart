import 'package:flutter/material.dart';

/// 节选状态枚举
enum SectionCheckState { none, some, all }

/// 纯函数：判断一节内所有 id 的选中状态
SectionCheckState sectionCheckState(Iterable<String> sectionIds, Set<String> selected) {
  final idList = sectionIds.toList();
  if (idList.isEmpty) return SectionCheckState.none;
  final selectedCount = idList.where((id) => selected.contains(id)).length;
  if (selectedCount == 0) return SectionCheckState.none;
  if (selectedCount == idList.length) return SectionCheckState.all;
  return SectionCheckState.some;
}

/// 勾选状态 → 图标与颜色（album_grid_view 节头与 MonthHeaderDelegate 月头共用映射）。
({IconData icon, Color color}) sectionCheckIconColor(
    SectionCheckState state, ColorScheme scheme) {
  return switch (state) {
    SectionCheckState.all => (icon: Icons.check_circle, color: scheme.primary),
    SectionCheckState.some => (icon: Icons.indeterminate_check_box, color: scheme.primary),
    // none 态随 scheme 走（B1 批）：白70 在明色主题 surface 上 ≈1:1 不可见。
    SectionCheckState.none => (
        icon: Icons.check_circle_outline,
        color: scheme.onSurfaceVariant
      ),
  };
}
