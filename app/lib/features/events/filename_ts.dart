/// B6 文件名时间戳层（P0 filename_ts.py 移植，2026-09-01 台账跟改；
/// 2026-09-23 契约§四：类目门改媒介门）。
///
/// 口径：**媒介门**——camera 有 EXIF 无需侧门；saved/screenshot/scan
/// 开（无 EXIF 者从文件名找时间；拍屏≠拍摄时刻的语义正确性让位于
/// 时间利用率，由 mtime 偏差护栏兜底）。4 正则（优先级从高到低，命中即停）：
///   unix10    10 位数字且秒落在 2011-2033      微信/QQ 保存图
///   ymdHms    20260827211613 形               微信图片_20260827211613
///   dashDot   2026-04-13 20.25 形             扫描全能王（文档门拒）
///   ymd8      20260413 形                     日粒度兜底
/// 校验域（全过才采信）：① 2010≤年≤当前年 ② 月/日/时/分合法
/// ③ 与 mtime 偏差 <30 天（防 md5/哈希伪时间戳污染时间轴——P0 实测
/// 反例 ded7278155ff...45033 命中 unix10 解出 2014）。
library;

class TsResult {
  const TsResult({required this.accepted, this.time, this.pattern, this.reason = ''});

  final bool accepted;
  final DateTime? time;
  final String? pattern;
  final String reason;
}

const int minYear = 2010;
const int maxDaysFromMtime = 30;

final RegExp _unix10 = RegExp(r'(1[3-9]\d{8})');
final RegExp _ymdHms = RegExp(r'(20\d{2})(\d{2})(\d{2})_?(\d{2})(\d{2})(\d{2})');
final RegExp _dashDot =
    RegExp(r'(20\d{2})[-._](\d{1,2})[-._](\d{1,2})[-. ](\d{1,2})[.](\d{1,2})');
final RegExp _ymd8 = RegExp(r'(20\d{2})(\d{2})(\d{2})');

/// [fname] 文件名；[mtime] 锚（无锚拒）；[isSaved] 媒介门（契约§四）：
/// camera 有 EXIF 无需侧门；saved/screenshot/scan 开。
TsResult parseFilenameTs(
  String? fname,
  DateTime? mtime,
  bool isSaved, {
  DateTime? now,
}) {
  final n = now ?? DateTime.now();
  if (!isSaved) {
    return const TsResult(
        accepted: false, reason: 'category_gate: camera 媒介, 不开侧门');
  }
  if (fname == null || fname.isEmpty) {
    return const TsResult(accepted: false, reason: 'no_filename');
  }

  // 候选（优先级序，命中即停）。
  DateTime? t;
  String? tag;
  final mu = _unix10.firstMatch(fname);
  if (mu != null) {
    final secs = int.parse(mu.group(1)!);
    t = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
    tag = 'unix10';
  }
  if (t == null) {
    final m = _ymdHms.firstMatch(fname);
    if (m != null) {
      t = _tryDate(m, [1, 2, 3, 4, 5, 6]);
      tag = 'ymd_hms';
    }
  }
  if (t == null) {
    final m = _dashDot.firstMatch(fname);
    if (m != null) {
      t = _tryDate(m, [1, 2, 3, 4, 5]);
      tag = 'dash_dot';
    }
  }
  if (t == null) {
    final m = _ymd8.firstMatch(fname);
    if (m != null) {
      t = _tryDate(m, [1, 2, 3]);
      tag = 'ymd8';
    }
  }
  if (t == null) {
    return const TsResult(accepted: false, reason: 'no_valid_pattern');
  }

  // 校验域①②：年域 + 日历合法性（_tryDate 内 try/catch）。
  if (t.year < minYear || t.year > n.year) {
    return TsResult(
        accepted: false, time: t, pattern: tag, reason: 'year_out_of_range');
  }
  // ③：mtime 偏差。
  if (mtime == null) {
    return TsResult(
        accepted: false, time: t, pattern: tag, reason: 'no_mtime_anchor');
  }
  if (t.difference(mtime).abs().inDays > maxDaysFromMtime) {
    return TsResult(
        accepted: false,
        time: t,
        pattern: tag,
        reason: 'mtime_deviation: ${t.difference(mtime).abs().inDays} 天');
  }
  return TsResult(accepted: true, time: t, pattern: tag, reason: 'ok');
}

DateTime? _tryDate(RegExpMatch m, List<int> groups) {
  final g = [for (final i in groups) int.parse(m.group(i)!)];
  try {
    return DateTime(g[0], g[1], g[2],
        groups.length > 3 ? g[3] : 0, groups.length > 4 ? g[4] : 0,
        groups.length > 5 ? g[5] : 0);
  } catch (_) {
    return null;
  }
}
