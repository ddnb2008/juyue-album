/// 活跃日事件模型（事件模型重构，2026-09-24 定稿）。
///
/// 模型（用户心智直译，plan 头"模型定义"节）：活跃日（当天参与照片
/// ≥ minDayPhotos）相邻连接成段；段首尾向外 ≤1 天有照片则整日吸收
/// （旅行尾巴）；散拍出局时间线。bridge/吸收天数是设计定值不进参数——
/// 隔天活跃日不连（五个隔天爆发日不是一段体验，ev02 教训）、gapH 型
/// 长串联否决（12 天 88 张违反心智）。
///
/// 参与口径（契约§四）：shootTime（exif）∪ fn_ts 侧门（非 camera
/// 媒介 + 四正则 + 30 天锚）；mtime 不参与。
///
/// 双库验证：25 段/均 12.5/最长 56（青岛=07-15~17 与 P0 黄金窗零偏差）。
library;

import 'filename_ts.dart';

class SegmentMember {
  const SegmentMember({required this.photoId, required this.time, required this.timeSrc});
  final String photoId;
  final DateTime time;

  /// 'exif' | 'fn_ts'
  final String timeSrc;
}

class DensitySegment {
  const DensitySegment({required this.segKey, required this.members, required this.dominantClusterId});
  final String segKey;
  final List<SegmentMember> members;

  /// 段内成员最多的簇（平票取时间先见）——类目/命名消费。
  final String? dominantClusterId;

  DateTime get start => members.first.time;
  DateTime get end => members.last.time;
  double get spanHours => end.difference(start).inMinutes / 60.0;
}

class DensityResult {
  const DensityResult({required this.segments, required this.strayIds, required this.noTimeIds});

  /// 事件段（按 start 升序）。
  final List<DensitySegment> segments;

  /// 散拍照（不在任何段窗口）——不进时间线，相册页按月可见。
  final List<String> strayIds;

  /// 无可信时间照片。
  final List<String> noTimeIds;
}

DateTime _dayOf(DateTime t) => DateTime(t.year, t.month, t.day);

/// [photoInputs] 元组 (photoId, shootTime, mediaSource.name, fileName)。
/// [clusterOf] photoId → clusterId?（无簇 null，不参与主簇统计）。
DensityResult segmentEvents({
  required List<(String, DateTime?, String, String?)> photoInputs,
  required String? Function(String) clusterOf,
  required int minDayPhotos,
  DateTime? Function(String pid)? mtimeOf,
  DateTime? now,
}) {
  final members = <SegmentMember>[];
  final noTime = <String>[];
  final clusterOfPid = <String, String?>{};
  for (final (pid, shoot, srcName, fname) in photoInputs) {
    clusterOfPid[pid] = clusterOf(pid);
    if (shoot != null) {
      members.add(SegmentMember(photoId: pid, time: shoot, timeSrc: 'exif'));
      continue;
    }
    final saved = srcName != 'camera';
    final ts = parseFilenameTs(fname, mtimeOf?.call(pid), saved, now: now);
    if (ts.accepted && ts.time != null) {
      members.add(SegmentMember(photoId: pid, time: ts.time!, timeSrc: 'fn_ts'));
    } else {
      noTime.add(pid);
    }
  }
  members.sort((a, b) => a.time.compareTo(b.time));

  // 按自然日分组。
  final byDay = <DateTime, List<SegmentMember>>{};
  for (final m in members) {
    byDay.putIfAbsent(_dayOf(m.time), () => []).add(m);
  }
  final activeDays = [
    for (final d in byDay.keys.toList()..sort())
      if (byDay[d]!.length >= minDayPhotos) d,
  ];

  // 相邻活跃日（差 1 天）连接；边界吸收 ≤1 天（有照片才延伸）。
  final segments = <DensitySegment>[];
  final coveredDays = <DateTime>{};
  var i = 0;
  while (i < activeDays.length) {
    var j = i;
    while (j + 1 < activeDays.length &&
        activeDays[j + 1].difference(activeDays[j]).inDays == 1) {
      j++;
    }
    // 先占位本段活跃日区间，再做吸收判断。
    var lo = activeDays[i];
    var hi = activeDays[j];
    for (var d = lo; !d.isAfter(hi); d = d.add(const Duration(days: 1))) {
      coveredDays.add(d);
    }
    // 相邻段的共享吸收日归先处理的段（占位检查），防成员重复计入。
    final dayBefore = lo.subtract(const Duration(days: 1));
    final dayAfter = hi.add(const Duration(days: 1));
    if (byDay.containsKey(dayBefore) && !coveredDays.contains(dayBefore)) {
      lo = dayBefore;
    }
    if (byDay.containsKey(dayAfter) && !coveredDays.contains(dayAfter)) {
      hi = dayAfter;
    }
    final seg = <SegmentMember>[
      for (final d in byDay.keys)
        if (!d.isBefore(lo) && !d.isAfter(hi)) ...byDay[d]!,
    ]..sort((a, b) => a.time.compareTo(b.time));
    for (var d = lo; !d.isAfter(hi); d = d.add(const Duration(days: 1))) {
      coveredDays.add(d);
    }
    segments.add(DensitySegment(
      segKey: 'seg${seg.first.time.millisecondsSinceEpoch}',
      members: seg,
      dominantClusterId: _dominantCluster(seg, clusterOfPid),
    ));
    i = j + 1;
  }

  final stray = [
    for (final m in members)
      if (!coveredDays.contains(_dayOf(m.time))) m.photoId,
  ];
  segments.sort((a, b) => a.start.compareTo(b.start));
  return DensityResult(segments: segments, strayIds: stray, noTimeIds: noTime);
}

String? _dominantCluster(
    List<SegmentMember> seg, Map<String, String?> clusterOfPid) {
  final cnt = <String, int>{};
  String? firstSeen;
  for (final m in seg) {
    final c = clusterOfPid[m.photoId];
    if (c == null) continue;
    cnt[c] = (cnt[c] ?? 0) + 1;
    firstSeen ??= c;
  }
  String? dom;
  var best = 0;
  cnt.forEach((c, n) {
    if (n > best || (n == best && c == firstSeen)) {
      best = n;
      dom = c;
    }
  });
  return dom;
}
