/// 簇显示名兜底（自 segment_profile._labelOf 提炼，2026-09-29）：
/// 非空 [name] ?? 成员 main_tag 多数票大类名（无 tag 记录 → '其他'）。
/// 分类页第三版与事件段条目共用同一口径（唯一依赖 domain/tag_taxonomy）。
library;

import '../../domain/tag_taxonomy.dart' show kMainTagNames;

String clusterLabel(String? name, List<String> pids, Map<String, int> tagOf) {
  if (name != null && name.isNotEmpty) return name;
  final cnt = <int, int>{};
  for (final pid in pids) {
    final t = tagOf[pid];
    if (t != null) cnt[t] = (cnt[t] ?? 0) + 1;
  }
  if (cnt.isEmpty) return kMainTagNames[7];
  final top = cnt.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  return top >= 0 && top < kMainTagNames.length ? kMainTagNames[top] : kMainTagNames[7];
}
