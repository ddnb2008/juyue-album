/// TimeGranularity enum + providers for day/week/month grouping.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/photo_meta.dart';
import '../classify/day_rows.dart' show buildDayRows, DaySection;
import '../../ui/widgets/month_group.dart' show MonthSection;
import '../scan/ingest_controller.dart'
    show mergedLibraryProvider, appDatabaseProvider;
import '../../ui/pages/album_page.dart' show visualVecsProvider;

/// Time granularity options for album view.
enum TimeGranularity { day, week, month }

/// TimeGranularity 状态控制器，支持 SharedPreferences 持久化。
final timeGranularityProvider =
    StateNotifierProvider<TimeGranularityController, TimeGranularity>(
  (ref) => TimeGranularityController()..load(),
);

class TimeGranularityController extends StateNotifier<TimeGranularity> {
  TimeGranularityController() : super(TimeGranularity.day);

  static const _kKey = 'album_grid_granularity';

  Future<void> load() async {
    // #54：SP 通道故障保默认 day（fail-close 到默认档，不裸抛）。
    try {
      final sp = await SharedPreferences.getInstance();
      final saved = sp.getString(_kKey);
      state = saved == 'week'
          ? TimeGranularity.week
          : saved == 'month'
              ? TimeGranularity.month
              : TimeGranularity.day;
    } catch (e) {
      debugPrint('[time-granularity] 偏好读取失败: $e');
    }
  }

  Future<void> set(TimeGranularity g) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_kKey, g.name);
      state = g;
    } catch (e) {
      debugPrint('[time-granularity] 偏好写入失败: $e');
    }
  }
}

/// Generic time grouping: returns `Map<time_key, photo_list>`.
/// [keyOf] returns time key based on granularity:
/// - day = "2026-10-14"
/// - week = "2026-W41" (ISO 8601)
/// - month = "2026-10"
Map<String, List<PhotoMeta>> groupPhotosByTime(
  List<PhotoMeta> photos,
  TimeGranularity granularity,
) {
  final groups = <String, List<PhotoMeta>>{};
  for (final p in photos) {
    final t = p.exifTime;
    if (t == null) {
      groups.putIfAbsent('未知时间', () => []).add(p);
      continue;
    }
    final key = switch (granularity) {
      TimeGranularity.day =>
        '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}',
      TimeGranularity.week => () {
        final (weekYear, week) = isoWeekYear(t);
        return '$weekYear-W${week.toString().padLeft(2, '0')}';
      }(),
      TimeGranularity.month =>
        '${t.year}-${t.month.toString().padLeft(2, '0')}',
    };
    groups.putIfAbsent(key, () => []).add(p);
  }
  return groups;
}

/// ISO 8601 week number and week-year.
/// Rule: week 1 = first week with ≥4 days in the new year; Monday-start.
(int, int) isoWeekYear(DateTime t) {
  final utc = DateTime.utc(t.year, t.month, t.day);
  // Thursday of this week determines the week-year.
  final thursday = utc.add(Duration(days: 4 - utc.weekday));
  final jan1 = DateTime.utc(thursday.year, 1, 1);
  final week = ((thursday.difference(jan1).inDays) ~/ 7) + 1;
  return (thursday.year, week);
}

/// Year section container (for week/month views).
class YearSection<T> {
  final int year;
  final List<T> items; // WeekSection or MonthSection
  YearSection(this.year, this.items);
}

/// Week section with date range label.
class WeekSection {
  final String weekKey; // "2026-W41"
  final String dateRange; // "10月6日-10月12日"
  final List<PhotoMeta> photos;
  WeekSection(this.weekKey, this.dateRange, this.photos);
}

/// 自适应周视图的图量分档阈值（真机 DB 快照 56 周实测：中位 29.5/p75 52/max 488）。
const int kAdaptiveFineMax = 30; // ≤ 30 张 → 逐天
const int kAdaptiveMediumMax = 60; // ≤ 60 张 → 2 天；> 60 → 整周（7 天）

/// 单调阶梯拟合：7 天窗口照片数 → 一节跨几天。纯函数，无状态。
/// 不变量：单调非减（n1 < n2 ⇒ span(n1) <= span(n2)）；值域严格 {1,2,7}。
/// 输入是该 ISO 周内（当月部分）已有照片数，非全库数/滚动平均。
int adaptiveSpanDays(int photosInWeek) =>
    photosInWeek <= kAdaptiveFineMax
        ? 1
        : photosInWeek <= kAdaptiveMediumMax
            ? 2
            : 7;

/// 自适应周视图的一节：label 为单日 '10月14日 周二' 或区间 '10月12日-10月18日'，
/// days 直接复用按事件的行数据（月→天→簇/散图行），不重新分簇。
class AdaptiveWeekSection {
  AdaptiveWeekSection(this.label, this.photoCount, this.days);

  final String label;
  final int photoCount;
  final List<DaySection> days;
}

/// Day view (event grouping + stray photos fallback).
/// Reuses existing buildDayRows.
final dayRowsProvider =
    FutureProvider.autoDispose<List<MonthSection<DaySection>>>((ref) async {
  final photos = await ref.watch(mergedLibraryProvider.future);
  final db = await ref.read(appDatabaseProvider.future);
  return buildDayRows(photos, db.clusterDao.loadMembership());
});

/// Week view: `List<YearSection<WeekSection>>`
final weekRowsProvider =
    FutureProvider.autoDispose<List<YearSection<WeekSection>>>((ref) async {
  final photos = await ref.watch(mergedLibraryProvider.future);
  return buildWeekRows(photos);
});

/// 自适应周视图 provider：与事件视图共享同一次向量解码（按 libraryVersion 记忆化）。
final adaptiveWeekRowsProvider =
    FutureProvider.autoDispose<List<YearSection<AdaptiveWeekSection>>>((ref) async {
  final photos = await ref.watch(mergedLibraryProvider.future);
  final db = await ref.read(appDatabaseProvider.future);
  final vecs = await ref.watch(visualVecsProvider.future);
  return buildAdaptiveWeekRows(photos, db.clusterDao.loadMembership(),
      vecOfPhoto: vecs);
});

/// Month view: `List<YearSection<MonthSection<PhotoMeta>>>`
final monthRowsProvider =
    FutureProvider.autoDispose<List<YearSection<MonthSection<PhotoMeta>>>>((ref) async {
  final photos = await ref.watch(mergedLibraryProvider.future);
  return buildMonthRows(photos);
});

/// Build week rows: group by ISO week, calculate date range labels.
/// Photos without EXIF time fall into 未知时间 section at the end.
List<YearSection<WeekSection>> buildWeekRows(List<PhotoMeta> photos) {
  final grouped = groupPhotosByTime(photos, TimeGranularity.week);

  // Sort weeks new→old (未知时间 sorts last alphabetically)
  final weeks = grouped.entries.toList()
    ..sort((a, b) => b.key.compareTo(a.key));

  final yearOf = <int, List<WeekSection>>{};
  WeekSection? unknownTimeSection;

  for (final w in weeks) {
    final weekKey = w.key;

    // 未知时间 sentinel: skip parsing, build special section
    if (weekKey == '未知时间') {
      unknownTimeSection = WeekSection(weekKey, '未知时间', w.value);
      continue;
    }

    // Parse "2026-W41" → year, week number
    final parts = weekKey.split('-W');
    final year = int.parse(parts[0]);
    final weekNum = int.parse(parts[1]);

    final dateRange = weekDateRange(year, weekNum);
    yearOf.putIfAbsent(year, () => []).add(
      WeekSection(weekKey, dateRange, w.value),
    );
  }

  final result = [
    for (final y in yearOf.entries.toList()..sort((a, b) => b.key.compareTo(a.key)))
      YearSection(y.key, y.value),
  ];

  // 未知时间 section at the very end (year = -1 sentinel)
  if (unknownTimeSection != null) {
    result.add(YearSection(-1, [unknownTimeSection]));
  }

  return result;
}

/// Build month rows: group by month.
/// Photos without EXIF time fall into 未知时间 section at the end.
List<YearSection<MonthSection<PhotoMeta>>> buildMonthRows(List<PhotoMeta> photos) {
  final grouped = groupPhotosByTime(photos, TimeGranularity.month);

  // Sort months new→old (未知时间 sorts last alphabetically)
  final months = grouped.entries.toList()
    ..sort((a, b) => b.key.compareTo(a.key));

  final yearOf = <int, List<MonthSection<PhotoMeta>>>{};
  MonthSection<PhotoMeta>? unknownTimeSection;

  for (final m in months) {
    final monthKey = m.key;

    // 未知时间 sentinel: skip parsing, build special section
    if (monthKey == '未知时间') {
      unknownTimeSection = MonthSection('未知时间', m.value);
      continue;
    }

    // Parse "2026-10" → year, month
    final parts = monthKey.split('-');
    final year = int.parse(parts[0]);
    final label = '$year年${parts[1]}月';

    yearOf.putIfAbsent(year, () => []).add(
      MonthSection(label, m.value),
    );
  }

  final result = [
    for (final y in yearOf.entries.toList()..sort((a, b) => b.key.compareTo(a.key)))
      YearSection(y.key, y.value),
  ];

  // 未知时间 section at the very end (year = -1 sentinel)
  if (unknownTimeSection != null) {
    result.add(YearSection(-1, [unknownTimeSection]));
  }

  return result;
}

/// 自适应周分节：复用按事件的 buildDayRows（月→天→簇行/散图行），
/// 每月内按 ISO 周归桶（代表照片 exifTime + isoWeekYear），桶内按 span 切块；
/// 未知时间的天落 -1 哨兵年垫底。纯函数、确定性。
///
/// ponytail: 保留旧 WeekSection/buildWeekRows/weekRowsProvider/weekDateRange 供既有
/// 十余个单测与回退使用；发布稳定一个周期后若无人引用再删，不为它重写测试。
/// 单日爆发（实测 max 381 张/日）仍是一节，靠簇行横滑承载；若数百张/日仍卡，
/// 下一步才按行分批（当前无需求，YAGNI）。
List<YearSection<AdaptiveWeekSection>> buildAdaptiveWeekRows(
  List<PhotoMeta> photos,
  Map<String, String> clusterOfPhoto, {
  Map<String, Float32List>? vecOfPhoto,
}) {
  final months = buildDayRows(photos, clusterOfPhoto, vecOfPhoto: vecOfPhoto);
  final yearOf = <int, List<AdaptiveWeekSection>>{};
  final unknownDays = <DaySection>[];

  for (final month in months) {
    if (month.ym == '未知时间') {
      for (final day in month.items) {
        unknownDays.add(day);
      }
      continue;
    }
    // 每月内按 ISO 周归桶；桶序与 days 一致（新→旧），每桶共享同一 span。
    final buckets = <String, List<DaySection>>{};
    final bucketKeys = <String>[];
    for (final day in month.items) {
      DateTime? representative;
      for (final row in day.rows) {
        for (final p in row.photos) {
          final t = p.exifTime;
          if (t != null) {
            representative = t;
            break;
          }
        }
        if (representative != null) break;
      }
      final t = representative;
      final key = t == null
          ? '未知时间'
          : () {
              final (weekYear, week) = isoWeekYear(t);
              return '$weekYear-W${week.toString().padLeft(2, '0')}';
            }();
      if (!buckets.containsKey(key)) bucketKeys.add(key);
      buckets.putIfAbsent(key, () => []).add(day);
    }

    for (final key in bucketKeys) {
      final days = buckets[key]!;
      if (key == '未知时间') {
        unknownDays.addAll(days);
        continue;
      }
      final count = days.fold<int>(0, (n, d) => n + d.photoCount);
      final span = adaptiveSpanDays(count);
      final weekYear = int.parse(key.split('-W').first);
      final sections = yearOf.putIfAbsent(weekYear, () => []);
      for (var i = 0; i < days.length; i += span) {
        final chunk = days.sublist(i, math.min(i + span, days.length));
        // days 新→旧：first=区间末端，last=起点；标签按日期正序展示。
        final label = chunk.length == 1
            ? _shortOf(chunk.first.dayLabel)
            : '${_shortOf(chunk.last.dayLabel)}-${_shortOf(chunk.first.dayLabel)}';
        final chunkCount = chunk.fold<int>(0, (n, d) => n + d.photoCount);
        sections.add(AdaptiveWeekSection(label, chunkCount, chunk));
      }
    }
  }

  final result = [
    for (final y in yearOf.entries.toList()..sort((a, b) => b.key.compareTo(a.key)))
      YearSection(y.key, y.value),
  ];
  if (unknownDays.isNotEmpty) {
    result.add(YearSection(-1, [
      AdaptiveWeekSection(
        '未知时间',
        unknownDays.fold<int>(0, (n, d) => n + d.photoCount),
        unknownDays,
      ),
    ]));
  }
  return result;
}

/// '10月14日 周二' → '10月14日'（零解析，仅前缀分割）。
String _shortOf(String dayLabel) => dayLabel.split(' ').first;

/// Calculate week date range: "10月6日-10月12日"
String weekDateRange(int year, int weekNum) {
  // ISO week: Monday of week 1 is the first Monday with ≥4 days in the new year
  // Formula: Jan 4 is always in week 1
  final jan4 = DateTime.utc(year, 1, 4);
  final mondayOfWeek1 = jan4.subtract(Duration(days: jan4.weekday - 1));
  final monday = mondayOfWeek1.add(Duration(days: (weekNum - 1) * 7));

  final sunday = monday.add(const Duration(days: 6));

  final startStr = '${monday.month}月${monday.day}日';
  final endStr = '${sunday.month}月${sunday.day}日';

  return '$startStr-$endStr';
}