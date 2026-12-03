/// M2 复合查询时间限定单测（P0 m2_composite 口径）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/search/time_query.dart';

void main() {
  final now = DateTime(2026, 9, 1);

  test('旅行词读 B2 窗口并剥词', () {
    final r = parseTimeQuery(
      '旅行时的海',
      travelWindows: [TimeWindow(DateTime(2026, 7, 15), DateTime(2026, 7, 17), '青岛')],
      now: now,
    );
    expect(r.sceneQuery, '海');
    expect(r.windows!.length, 1);
    expect(r.windows!.first.label, contains('青岛'));
  });

  test('去年 → 去年日历窗', () {
    final r = parseTimeQuery('去年在海边拍的日落', travelWindows: const [], now: now);
    expect(r.sceneQuery, contains('海边'));
    expect(r.windows!.single.start.year, 2025);
    expect(r.windows!.single.end.year, 2025);
  });

  test('2026年7月 → 该月窗', () {
    final r = parseTimeQuery('2026年7月的海鲜', travelWindows: const [], now: now);
    expect(r.sceneQuery, contains('海鲜'));
    expect(r.windows!.single.start, DateTime(2026, 7, 1));
    expect(r.windows!.single.end, DateTime(2026, 7, 31, 23, 59, 59));
  });

  test('无时间词 → windows null 原样', () {
    final r = parseTimeQuery('布偶猫', travelWindows: const [], now: now);
    expect(r.sceneQuery, '布偶猫');
    expect(r.windows, isNull);
  });

  test('inAnyWindow：边界与排除', () {
    final w = [TimeWindow(DateTime(2026, 7, 1), DateTime(2026, 7, 31), '7月')];
    expect(inAnyWindow(DateTime(2026, 7, 15), w), isTrue);
    expect(inAnyWindow(DateTime(2026, 8, 1), w), isFalse);
    expect(inAnyWindow(null, w), isFalse); // noTime 排除
    expect(inAnyWindow(DateTime(2026, 8, 1), null), isTrue); // 无过滤
  });

  test('最近7天 → 7 天窗与标签（防 30 硬编码回归）', () {
    final r = parseTimeQuery('最近7天的猫', travelWindows: const [], now: now);
    expect(r.sceneQuery, '猫');
    expect(r.windows!.single.start, now.subtract(const Duration(days: 7)));
    expect(r.windows!.single.end, now);
    expect(r.windows!.single.label, '最近7天');
  });

  test('最近90天 → 90 天窗与标签', () {
    final r = parseTimeQuery('最近90天', travelWindows: const [], now: now);
    expect(r.windows!.single.start, now.subtract(const Duration(days: 90)));
    expect(r.windows!.single.end, now);
    expect(r.windows!.single.label, '最近90天');
  });

  test('旅行词但库内无旅行实体 → windows null，场景词照常（不全灭）', () {
    final r = parseTimeQuery('这次旅行的海', travelWindows: const [], now: now);
    expect(r.sceneQuery, '海');
    expect(r.windows, isNull);
  });

  test('旅行词命中实体 → 窗口保留且过滤仍生效', () {
    final r = parseTimeQuery(
      '旅行时的海',
      travelWindows: [TimeWindow(DateTime(2026, 7, 15), DateTime(2026, 7, 17), '青岛')],
      now: now,
    );
    expect(r.windows, isNotNull);
    expect(inAnyWindow(DateTime(2026, 7, 16), r.windows), isTrue);
    expect(inAnyWindow(DateTime(2026, 8, 16), r.windows), isFalse);
  });
}
