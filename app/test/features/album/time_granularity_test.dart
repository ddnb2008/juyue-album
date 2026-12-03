import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/album/time_granularity.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/day_rows.dart'
    show buildDayRows;

void main() {
  group('groupPhotosByTime', () {
    test('按日分组：exifTime→日键', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 14)),
        _photo('p2', DateTime(2026, 10, 14)),
        _photo('p3', DateTime(2026, 10, 13)),
      ];
      final groups = groupPhotosByTime(photos, TimeGranularity.day);
      expect(groups.keys, containsAll(['2026-10-14', '2026-10-13']));
      expect(groups['2026-10-14']!.length, 2);
      expect(groups['2026-10-13']!.length, 1);
    });

    test('按周分组：exifTime→ISO周键', () {
      // 2026-10-12 is Monday of week 42 (2026-W42)
      final photos = [
        _photo('p1', DateTime(2026, 10, 12)), // Monday of W42
        _photo('p2', DateTime(2026, 10, 14)), // Wednesday of W42
        _photo('p3', DateTime(2026, 10, 18)), // Sunday of W42
        _photo('p4', DateTime(2026, 10, 19)), // Monday of W43
      ];
      final groups = groupPhotosByTime(photos, TimeGranularity.week);
      expect(groups.keys, containsAll(['2026-W42', '2026-W43']));
      expect(groups['2026-W42']!.length, 3);
      expect(groups['2026-W43']!.length, 1);
    });

    test('按月分组：exifTime→月键', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 1)),
        _photo('p2', DateTime(2026, 10, 31)),
        _photo('p3', DateTime(2026, 9, 30)),
      ];
      final groups = groupPhotosByTime(photos, TimeGranularity.month);
      expect(groups.keys, containsAll(['2026-10', '2026-09']));
      expect(groups['2026-10']!.length, 2);
      expect(groups['2026-09']!.length, 1);
    });

    test('无exifTime照片归入"未知时间"', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 14)),
        _photoNull('p2'),
      ];
      final groups = groupPhotosByTime(photos, TimeGranularity.day);
      expect(groups.keys, containsAll(['2026-10-14', '未知时间']));
      expect(groups['未知时间']!.length, 1);
    });

    test('零填充：月/日/周编号<10补零', () {
      final photos = [
        _photo('p1', DateTime(2026, 1, 5)), // 2026-01-05, W1
        _photo('p2', DateTime(2026, 2, 3)), // 2026-02-03, W6
      ];
      final dayGroups = groupPhotosByTime(photos, TimeGranularity.day);
      expect(dayGroups.keys, containsAll(['2026-01-05', '2026-02-03']));

      final monthGroups = groupPhotosByTime(photos, TimeGranularity.month);
      expect(monthGroups.keys, containsAll(['2026-01', '2026-02']));

      final weekGroups = groupPhotosByTime(photos, TimeGranularity.week);
      // Week keys should have zero-padded week numbers
      expect(weekGroups.keys.every((k) => RegExp(r'\d{4}-W\d{2}').hasMatch(k)), isTrue);
    });
  });

  group('isoWeekYear', () {
    test('ISO周计算：2026-10-14→(2026, 42)', () {
      final (year, week) = isoWeekYear(DateTime(2026, 10, 14));
      expect(year, 2026);
      expect(week, 42);
    });

    test('跨年边界：2025-12-29（周一）→2026-W1', () {
      // 2025-12-29 is Monday of week 1 of 2026
      final (year, week) = isoWeekYear(DateTime(2025, 12, 29));
      expect(year, 2026);
      expect(week, 1);
    });

    test('跨年边界：2026-12-31（周四）→2026-W53', () {
      // 2026-12-31 is Thursday of week 53 of 2026
      final (year, week) = isoWeekYear(DateTime(2026, 12, 31));
      expect(year, 2026);
      expect(week, 53);
    });

    test('跨年边界：2027-01-01（周五）→2026-W53', () {
      // 2027-01-01 is Friday, still in week 53 of 2026
      final (year, week) = isoWeekYear(DateTime(2027, 1, 1));
      expect(year, 2026);
      expect(week, 53);
    });

    test('跨年边界：2027-01-04（周一）→2027-W1', () {
      // 2027-01-04 is Monday of week 1 of 2027
      final (year, week) = isoWeekYear(DateTime(2027, 1, 4));
      expect(year, 2027);
      expect(week, 1);
    });

    test('跨年边界：2020-12-31（周四）→2020-W53', () {
      // 2020 is a leap year with week 53
      final (year, week) = isoWeekYear(DateTime(2020, 12, 31));
      expect(year, 2020);
      expect(week, 53);
    });
  });

  group('buildWeekRows', () {
    test('返回结构：List<YearSection<WeekSection>>', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 12)), // W42
        _photo('p2', DateTime(2026, 10, 19)), // W43
        _photo('p3', DateTime(2025, 12, 29)), // 2026-W1
      ];
      final rows = buildWeekRows(photos);

      expect(rows.length, 1); // Only 2026 (2025-12-29 belongs to 2026-W1)
      expect(rows[0].year, 2026); // Sorted new→old
      expect(rows[0].items.length, 3); // W43, W42, W1
    });

    test('WeekSection字段：weekKey/dateRange/photos', () {
      final photos = [_photo('p1', DateTime(2026, 10, 12))];
      final rows = buildWeekRows(photos);

      final section = rows.first.items.first;
      expect(section.weekKey, '2026-W42');
      expect(section.dateRange, isNotEmpty);
      expect(section.photos.length, 1);
    });

    test('无exifTime照片不炸：归入未知时间节', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 12)), // W42
        _photo('p2', DateTime(2026, 10, 5)), // W41
        _photoNull('null1'),
        _photoNull('null2'),
      ];

      // Must not throw
      expect(() => buildWeekRows(photos), returnsNormally);

      final rows = buildWeekRows(photos);

      // Real sections newest-first
      expect(rows.length, 2);
      expect(rows[0].year, 2026);
      expect(rows[0].items.length, 2); // W42, W41
      expect(rows[0].items[0].weekKey, '2026-W42');
      expect(rows[0].items[1].weekKey, '2026-W41');

      // Unknown time section at end (year = -1 sentinel)
      expect(rows[1].year, -1);
      expect(rows[1].items.length, 1);
      final unknownSection = rows[1].items.first;
      expect(unknownSection.weekKey, '未知时间');
      expect(unknownSection.dateRange, '未知时间');
      expect(unknownSection.photos.length, 2);
      expect(unknownSection.photos.map((p) => p.id), containsAll(['null1', 'null2']));
    });

    test('全部无exifTime：仅未知时间节', () {
      final photos = [
        _photoNull('null1'),
        _photoNull('null2'),
      ];

      final rows = buildWeekRows(photos);

      expect(rows.length, 1);
      expect(rows[0].year, -1);
      expect(rows[0].items.length, 1);
      expect(rows[0].items.first.weekKey, '未知时间');
      expect(rows[0].items.first.photos.length, 2);
    });

    test('无未知时间：未知时间节不存在', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 12)),
      ];

      final rows = buildWeekRows(photos);

      expect(rows.length, 1);
      expect(rows[0].year, 2026);
      // No year = -1 section
      expect(rows.every((y) => y.year >= 0), isTrue);
    });
  });

  group('buildMonthRows', () {
    test('返回结构：List<YearSection<MonthSection>>', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 1)),
        _photo('p2', DateTime(2026, 9, 1)),
        _photo('p3', DateTime(2025, 12, 1)),
      ];
      final rows = buildMonthRows(photos);

      expect(rows.length, 2); // 2026 and 2025
      expect(rows[0].year, 2026);
      expect(rows[0].items.length, 2); // Oct, Sep
      expect(rows[1].year, 2025);
      expect(rows[1].items.length, 1); // Dec
    });

    test('MonthSection标签："2026年10月"格式', () {
      final photos = [_photo('p1', DateTime(2026, 10, 1))];
      final rows = buildMonthRows(photos);

      final section = rows.first.items.first;
      expect(section.ym, '2026年10月');
      expect(section.items.length, 1);
    });

    test('无exifTime照片不炸：归入未知时间节', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 1)), // Oct
        _photo('p2', DateTime(2026, 9, 1)), // Sep
        _photoNull('null1'),
        _photoNull('null2'),
      ];

      // Must not throw
      expect(() => buildMonthRows(photos), returnsNormally);

      final rows = buildMonthRows(photos);

      // Real sections newest-first
      expect(rows.length, 2);
      expect(rows[0].year, 2026);
      expect(rows[0].items.length, 2); // Oct, Sep
      expect(rows[0].items[0].ym, '2026年10月');
      expect(rows[0].items[1].ym, '2026年09月');

      // Unknown time section at end (year = -1 sentinel)
      expect(rows[1].year, -1);
      expect(rows[1].items.length, 1);
      final unknownSection = rows[1].items.first;
      expect(unknownSection.ym, '未知时间');
      expect(unknownSection.items.length, 2);
      expect(unknownSection.items.map((p) => p.id), containsAll(['null1', 'null2']));
    });

    test('全部无exifTime：仅未知时间节', () {
      final photos = [
        _photoNull('null1'),
        _photoNull('null2'),
      ];

      final rows = buildMonthRows(photos);

      expect(rows.length, 1);
      expect(rows[0].year, -1);
      expect(rows[0].items.length, 1);
      expect(rows[0].items.first.ym, '未知时间');
      expect(rows[0].items.first.items.length, 2);
    });

    test('无未知时间：未知时间节不存在', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 1)),
      ];

      final rows = buildMonthRows(photos);

      expect(rows.length, 1);
      expect(rows[0].year, 2026);
      // No year = -1 section
      expect(rows.every((y) => y.year >= 0), isTrue);
    });
  });

  group('adaptiveSpanDays', () {
    test('阶梯阈值：0/1/30→1，31/60→2，61/488→7', () {
      expect(adaptiveSpanDays(0), 1);
      expect(adaptiveSpanDays(1), 1);
      expect(adaptiveSpanDays(30), 1);
      expect(adaptiveSpanDays(31), 2);
      expect(adaptiveSpanDays(60), 2);
      expect(adaptiveSpanDays(61), 7);
      expect(adaptiveSpanDays(488), 7);
    });

    test('单调非减且值域严格 {1,2,7}', () {
      var prev = 0;
      final values = <int>{};
      for (var n = 0; n <= 600; n++) {
        final span = adaptiveSpanDays(n);
        expect(span, greaterThanOrEqualTo(prev));
        values.add(span);
        prev = span;
      }
      expect(values, {1, 2, 7});
    });
  });

  group('buildAdaptiveWeekRows', () {
    test('10 张集中一天：1 节 1 天，行与 buildDayRows 同源', () {
      final photos = [
        for (var i = 0; i < 10; i++) _photo('p$i', DateTime(2026, 10, 14)),
      ];
      final rows = buildAdaptiveWeekRows(photos, {});
      expect(rows.length, 1);
      expect(rows.first.year, 2026);
      expect(rows.first.items.length, 1);
      final section = rows.first.items.first;
      expect(section.days.length, 1);
      expect(section.photoCount, 10);
      expect(section.label, '10月14日');

      final reference = buildDayRows(photos, {}).first.items.first;
      expect(section.days.first.dayLabel, reference.dayLabel);
      expect(
        section.days.first.rows.map((r) => r.photos.map((p) => p.id).toList()),
        reference.rows.map((r) => r.photos.map((p) => p.id).toList()),
      );
    });

    test('100 张跨 7 天：1 节 7 天，photoCount==100', () {
      final photos = [
        for (var d = 12; d <= 18; d++)
          for (var i = 0; i < (d == 18 ? 16 : 14); i++)
            _photo('p${d}_$i', DateTime(2026, 10, d)),
      ];
      final rows = buildAdaptiveWeekRows(photos, {});
      expect(rows.length, 1);
      expect(rows.first.items.length, 1);
      final section = rows.first.items.first;
      expect(section.days.length, 7);
      expect(section.photoCount, 100);
      expect(section.label, '10月12日-10月18日');
    });

    test('31 张跨 2 天：2 天一块，label 为日期区间', () {
      final photos = [
        for (var i = 0; i < 15; i++) _photo('a$i', DateTime(2026, 10, 14)),
        for (var i = 0; i < 16; i++) _photo('b$i', DateTime(2026, 10, 13)),
      ];
      final rows = buildAdaptiveWeekRows(photos, {});
      final sections = rows.single.items;
      expect(sections.length, 1);
      expect(sections.single.photoCount, 31);
      expect(sections.single.days.length, 2);
      expect(sections.single.label, '10月13日-10月14日');
    });

    test('未知时间照片：末尾 year==-1 哨兵节', () {
      final photos = [
        _photo('p1', DateTime(2026, 10, 14)),
        _photoNull('null1'),
      ];
      final rows = buildAdaptiveWeekRows(photos, {});
      expect(rows.length, 2);
      expect(rows.last.year, -1);
      expect(rows.last.items.single.label, '未知时间');
      expect(rows.last.items.single.photoCount, 1);
      expect(rows.last.items.single.days.single.dayLabel, '未知时间');
    });

    test('381 张同日 + 其他天：爆发日仍一节（span=7 不拆天）', () {
      final photos = [
        for (var i = 0; i < 381; i++) _photo('big$i', DateTime(2026, 10, 14)),
        for (var i = 0; i < 5; i++) _photo('s12_$i', DateTime(2026, 10, 12)),
      ];
      final rows = buildAdaptiveWeekRows(photos, {});
      final sections = rows.single.items;
      expect(sections.single.days.length, 2); // 386 张 → span 7，全周一块
      final bigDay = sections.single.days.firstWhere(
        (d) => d.photoCount == 381,
      );
      expect(bigDay.rows.expand((r) => r.photos).length, 381);
      expect(sections.single.photoCount, 386);
      expect(sections.single.days.firstWhere((d) => d.photoCount == 381).dayLabel,
          '10月14日 周三');
    });

    test('同输入两次：labels 完全一致（确定性）', () {
      final photos = [
        for (var d = 12; d <= 18; d++)
          for (var i = 0; i < 10; i++) _photo('p${d}_$i', DateTime(2026, 10, d)),
        _photoNull('null1'),
      ];
      final first = buildAdaptiveWeekRows(photos, {});
      final second = buildAdaptiveWeekRows(photos, {});
      List<String> labelsOf(List<YearSection<AdaptiveWeekSection>> rows) =>
          [for (final y in rows) for (final s in y.items) s.label];
      expect(labelsOf(second), labelsOf(first));
      expect(labelsOf(first), isNotEmpty);
    });
  });

  group('weekDateRange', () {
    test('周日期范围："10月5日-10月11日"格式', () {
      // 2026-W42: Oct 12 (Mon) - Oct 18 (Sun)
      final range = weekDateRange(2026, 42);
      expect(range, '10月12日-10月18日');
    });

    test('跨月周："9月28日-10月4日"', () {
      // 2026-W40: Sep 28 (Mon) - Oct 4 (Sun)
      final range = weekDateRange(2026, 40);
      expect(range, '9月28日-10月4日');
    });

    test('跨年周："12月29日-1月4日"', () {
      // 2026-W1: Dec 29, 2025 (Mon) - Jan 4, 2026 (Sun)
      final range = weekDateRange(2026, 1);
      expect(range, '12月29日-1月4日');
    });
  });
}

PhotoMeta _photo(String id, DateTime exifTime) {
  return PhotoMeta(
    id: id,
    path: '/path/$id',
    sha256: 'hash_$id',
    modality: MediaModality.photo,
    exifTime: exifTime,
  );
}

PhotoMeta _photoNull(String id) {
  return PhotoMeta(
    id: id,
    path: '/path/$id',
    sha256: 'hash_$id',
    modality: MediaModality.photo,
    exifTime: null,
  );
}