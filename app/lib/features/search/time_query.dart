/// M2 复合查询时间限定（P0 m2_composite.py 移植，2026-09-01 台账跟改）。
///
/// 「<时间限定><场景词>」→ 时间窗 + 剩余场景词。旅行词特殊：读 B2
/// 旅行实体时间窗（可多段）。时间过滤纯本地（EXIF ∈ 窗口；noTime
/// 图天然排除），与场景路（向量召回+rerank）取交集。
library;

class TimeWindow {
  const TimeWindow(this.start, this.end, this.label);

  final DateTime start;
  final DateTime end;
  final String label;
}

class ParsedTimeQuery {
  const ParsedTimeQuery({required this.sceneQuery, this.windows});

  /// 剩余场景词（无时间词时 = 原 query）。
  final String sceneQuery;

  /// null = 无时间限定。旅行词但库内无旅行实体时同样为 null（空窗集
  /// 若当过滤会全灭成假 no_result，场景词应照常检索）。
  final List<TimeWindow>? windows;
}

final List<(RegExp, String)> _travelWords = [
  (RegExp(r'(?:这次|那次的)?旅行(?:期间|时)?'), ''),
  (RegExp(r'旅游(?:期间|时)?'), ''),
  (RegExp(r'出游|出行'), ''),
];

/// 解析时间限定。旅行窗由调用方注入（travelWindows 为 B2 产物）。
ParsedTimeQuery parseTimeQuery(
  String query, {
  required List<TimeWindow> travelWindows,
  DateTime? now,
}) {
  final n = now ?? DateTime.now();
  var rest = query;

  // 旅行词优先（B2 联动）。
  for (final (re, _) in _travelWords) {
    if (re.hasMatch(rest)) {
      rest = rest.replaceAll(re, '');
      for (final w in _travelWords) {
        rest = rest.replaceAll(w.$1, '');
      }
      rest = _cleanConnectives(rest);
      // 库内无旅行实体 → 空窗集按无时间限定处理，场景词照常走检索。
      return ParsedTimeQuery(
          sceneQuery: rest,
          windows: travelWindows.isEmpty ? null : travelWindows);
    }
  }

  // 具体年（-月）。
  final my = RegExp(r'(20\d{2})[-年](\d{1,2})?').firstMatch(rest);
  if (my != null) {
    final y = int.parse(my.group(1)!);
    final mRaw = my.group(2);
    final m = mRaw != null ? int.parse(mRaw) : null;
    if (m != null && (m < 1 || m > 12)) {
      throw FormatException('月份必须是 1-12，但输入了 "$mRaw"');
    }
    final t0 = DateTime(y, m ?? 1, 1);
    final t1 = m == null
        ? DateTime(y, 12, 31, 23, 59, 59)
        : (m < 12
            ? DateTime(y, m + 1, 1).subtract(const Duration(seconds: 1))
            : DateTime(y, 12, 31, 23, 59, 59));
    rest = rest.replaceAll(my.group(0)!, '');
    return ParsedTimeQuery(
        sceneQuery: _cleanConnectives(rest),
        windows: [TimeWindow(t0, t1, '$y 年${m ?? ''} 月')]);
  }

  // 固定词表（回调收 match 以取捕获组，如「最近N天」的 N）。
  final rules = <(RegExp, TimeWindow Function(DateTime, RegExpMatch))>[
    (
      RegExp(r'去年'),
      (v, _) => TimeWindow(DateTime(v.year - 1, 1, 1),
          DateTime(v.year - 1, 12, 31, 23, 59, 59), '去年'),
    ),
    (
      RegExp(r'今年'),
      (v, _) => TimeWindow(DateTime(v.year, 1, 1), v, '今年'),
    ),
    (
      RegExp(r'(?:这个月|本月)'),
      (v, _) => TimeWindow(DateTime(v.year, v.month, 1), v, '本月'),
    ),
    (
      RegExp(r'上个月'),
      (v, _) => v.month > 1
          ? TimeWindow(DateTime(v.year, v.month - 1, 1),
              DateTime(v.year, v.month, 1).subtract(const Duration(seconds: 1)), '上个月')
          : TimeWindow(DateTime(v.year - 1, 12, 1),
              DateTime(v.year - 1, 12, 31, 23, 59, 59), '上个月'),
    ),
    (
      RegExp(r'最近(\d+)天'),
      (v, m) {
        final d = int.parse(m.group(1)!);
        return TimeWindow(v.subtract(Duration(days: d)), v, '最近$d天');
      },
    ),
    (
      RegExp(r'最近一个月'),
      (v, _) => TimeWindow(v.subtract(const Duration(days: 30)), v, '最近一个月'),
    ),
  ];
  for (final (re, fn) in rules) {
    final m = re.firstMatch(rest);
    if (m != null) {
      final w = fn(n, m);
      rest = rest.replaceAll(m.group(0)!, '');
      return ParsedTimeQuery(
          sceneQuery: _cleanConnectives(rest), windows: [w]);
    }
  }
  return ParsedTimeQuery(sceneQuery: query, windows: null);
}

String _cleanConnectives(String s) =>
    s.replaceAll(RegExp(r'^[的拍照片月\s]+|[的拍照片月\s]+$'), '').trim();

/// 时间过滤：photo 在任一窗口内（EXIF 时间）。
bool inAnyWindow(DateTime? exifTime, List<TimeWindow>? windows) {
  if (windows == null || windows.isEmpty) return windows == null;
  if (exifTime == null) return false;
  for (final w in windows) {
    if (!exifTime.isBefore(w.start) && !exifTime.isAfter(w.end)) return true;
  }
  return false;
}
