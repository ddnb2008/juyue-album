/// 段画像纯函数（v3 段容器/簇条目，2026-09-25）：多主题判定三处复用
///（event_controller 段名兜底 / event_vlm_controller 跳过 / 时间流 UI
/// 条目化）。判定口径全库统一：段内"≥2 张成员的簇"≥2 个即多主题
///（单张簇不算条目）。
library;

import '../classify/cluster_label.dart';

/// 段内主题条目：一个 ≥2 张成员的簇。
class SegmentTheme {
  const SegmentTheme({
    required this.clusterId,
    required this.label,
    required this.count,
    required this.photoIds,
  });

  final String clusterId;

  /// 条目名：非空簇名 ?? tag 大类名（有名簇 29/79，断供防护）。
  final String label;
  final int count;
  final List<String> photoIds;
}

/// 段内主题条目列表（count 降序）。条目=段内 ≥2 张的簇；条目外成员
///（单张簇+无簇）归 loose 概念，由调用方处理。
List<SegmentTheme> segmentThemes({
  required List<String> memberPids,
  required String? Function(String) clusterOf,
  required Map<String, int> tagOf,
  required Map<String, String?> clusterNames,
}) {
  // 按簇聚成员（保成员原顺序）；无簇成员不进条目。
  final pidsByCluster = <String, List<String>>{};
  for (final pid in memberPids) {
    final cid = clusterOf(pid);
    if (cid == null) continue;
    pidsByCluster.putIfAbsent(cid, () => []).add(pid);
  }
  final entries =
      pidsByCluster.entries.where((e) => e.value.length >= 2).toList();
  // count 降序；并列保持首现顺序（List.sort 不稳定，显式带首现下标）。
  final firstSeen = {
    for (var i = 0; i < entries.length; i++) entries[i].key: i,
  };
  entries.sort((a, b) {
    final byCount = b.value.length.compareTo(a.value.length);
    return byCount != 0 ? byCount : firstSeen[a.key]!.compareTo(firstSeen[b.key]!);
  });
  return [
    for (final e in entries)
      SegmentTheme(
        clusterId: e.key,
        // 条目名：非空簇名 ?? 条目内 tag 多数票大类名（无 tag 记录 → '其他'）。
        label: clusterLabel(clusterNames[e.key], e.value, tagOf),
        count: e.value.length,
        photoIds: e.value,
      ),
  ];
}

/// 多主题段判定（口径：≥2 个 ≥2 张簇条目）。
bool isMultiTheme(List<SegmentTheme> themes) => themes.length >= 2;

/// 段日期名：同日 "M月d日"；跨日（同月）"M月d日-d日"；跨月 "M月d日~M月d日"。
String dateLabelOf(int startMs, int endMs) {
  final s = DateTime.fromMillisecondsSinceEpoch(startMs);
  final e = DateTime.fromMillisecondsSinceEpoch(endMs);
  if (s.year == e.year && s.month == e.month && s.day == e.day) {
    return '${s.month}月${s.day}日';
  }
  if (s.year == e.year && s.month == e.month) {
    return '${s.month}月${s.day}日-${e.day}日';
  }
  return '${s.month}月${s.day}日~${e.month}月${e.day}日';
}
