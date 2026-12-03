library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/photo_meta.dart';
import '../scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;

class MemoryGroup {
  const MemoryGroup(this.yearsAgo, this.photos,
      {this.usedNearbyFallback = false});
  final int yearsAgo;
  final List<PhotoMeta> photos;

  /// 当天无照片才回退 ±3 天取图；卡片据此披露「当天无照片，展示附近日期」。
  final bool usedNearbyFallback;
}

/// C 案两处 UI 与 agent 回执共用的诚实披露句（中文，逐字上屏）。
const kMemoriesFallbackLine = '当天无照片，展示附近日期';

/// 年前锚点：2/29 在非闰年回退 2/28（Dart 非法日期构造直接抛
/// ArgumentError，预审 M2——闰年 2/29 打开相册不得崩）。
DateTime _anchorOf(DateTime now, int y) {
  final year = now.year - y;
  if (now.month == 2 && now.day == 29) {
    final leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    return DateTime(year, 2, leap ? 29 : 28);
  }
  return DateTime(year, now.month, now.day);
}

/// [anchor] ±[days] 天的左闭右开日窗；days=0 即严格当天。纯函数。
(DateTime, DateTime) memoryDayWindow(DateTime anchor, int days) => (
      anchor.subtract(Duration(days: days)),
      anchor.add(Duration(days: days + 1)),
    );

bool _inWindow(DateTime t, DateTime anchor, int days) {
  final (lo, hi) = memoryDayWindow(anchor, days);
  return !t.isBefore(lo) && t.isBefore(hi);
}

/// C 案回退点：下一行改 false 即恢复旧「直接 ±3 天模糊窗」且不披露。
const strictSameDayFirst = true;

/// 今日回忆：1..[maxYears] 年严格同日优先，当天无照片才回退 ±[windowDays] 天。
/// 纯函数，零云端；两日窗都空则不产组（空态由 UI 隐藏）。
List<MemoryGroup> memoriesOf(List<PhotoMeta> all,
    {required DateTime now, int maxYears = 3, int windowDays = 3}) {
  final anchors = <int, DateTime>{
    for (var y = 1; y <= maxYears; y++) y: _anchorOf(now, y),
  };
  final sameDay = <int, List<PhotoMeta>>{
    for (var y = 1; y <= maxYears; y++) y: [],
  };
  final nearby = <int, List<PhotoMeta>>{
    for (var y = 1; y <= maxYears; y++) y: [],
  };
  for (final m in all) {
    final t = m.exifTime;
    if (t == null) continue;
    for (var y = 1; y <= maxYears; y++) {
      final a = anchors[y]!;
      if (_inWindow(t, a, 0)) sameDay[y]!.add(m);
      if (_inWindow(t, a, windowDays)) nearby[y]!.add(m);
    }
  }
  return [
    for (var y = 1; y <= maxYears; y++)
      if (strictSameDayFirst && sameDay[y]!.isNotEmpty)
        MemoryGroup(y, sameDay[y]!)
      else if (nearby[y]!.isNotEmpty)
        MemoryGroup(y, nearby[y]!,
            usedNearbyFallback: strictSameDayFirst),
  ];
}

final memoriesProvider =
    FutureProvider.autoDispose<List<MemoryGroup>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return memoriesOf(db.photoMeta.listAll(), now: DateTime.now());
});
