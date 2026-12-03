/// 簇级大类终审（决策收敛 B，2026-09-23）：单张锚错标不再翻整簇。
///
/// 背景：簇视图大类此前 = 成员 mainTag 裸多数票——锚分类器（GT
/// 0.841）错一枚就改写整簇归属（真机病例：人物簇多数被标 7=其他，
/// 整簇进"其他"节；rawTags 断供时 mainTag 兜底也是 7）。
///
/// 证据位阶（同构于旧成员级位阶仲裁）：
/// 1. 文字域 modality 多数（强信号：modality 已过位阶仲裁）→ 0/1；
/// 2. 照片域 tag 加权多数：rep 图 ×2（rep=质心最近成员，簇的代表；
///    平票时 rep 方胜——不发明证据，但代表有权打破平局）；
/// 3. 无任何 tag → -1（未分类）。
///
/// 纯函数（单测锚点）；簇视图（8 大类）与时间轴（11 类，
/// categoryOfMainTag 投影）共用同一终审。
library;

int arbiterMainTag({
  required Map<int, int> tagCounts, // 成员 main_tag 计数（photo_tag.main_tag）
  int? repTag, // 簇代表图 main_tag（cluster.rep_photo_id 的 tag）
  required Map<String, int> modalityCounts, // key: modality.name
}) {
  // 1) 文字域 modality 多数。
  final scr = modalityCounts['screenshot'] ?? 0;
  final doc = modalityCounts['document'] ?? 0;
  final ph = modalityCounts['photo'] ?? 0;
  if (scr + doc > ph) return doc > scr ? 1 : 0;

  // 2) 照片域：tag 加权多数（rep ×2；平票 rep 方胜）。
  final w = <int, int>{...tagCounts};
  if (repTag != null) w[repTag] = (w[repTag] ?? 0) + 2;
  if (w.isEmpty) return -1;
  var best = -1;
  var bestC = 0;
  w.forEach((t, c) {
    if (c > bestC || (c == bestC && t == repTag)) {
      bestC = c;
      best = t;
    }
  });
  return best;
}
