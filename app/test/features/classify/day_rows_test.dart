/// 相册「按事件」视图按天簇分行纯函数测试。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/day_rows.dart';

PhotoMeta _p(String id, DateTime? t) => PhotoMeta(
      id: id,
      path: '/x/$id',
      sha256: id,
      modality: MediaModality.photo,
      exifTime: t,
    );

void main() {
  test('用户基准例：A簇3张一行、B簇4张一行、散图并入一条小行垫底', () {
    final day = DateTime(2026, 9, 20);
    final photos = [
      _p('s1', day.add(const Duration(hours: 8))),  // 散图（无簇）
      _p('a1', day.add(const Duration(hours: 10))), // A 簇
      _p('a2', day.add(const Duration(hours: 11))),
      _p('a3', day.add(const Duration(hours: 12))),
      _p('b1', day.add(const Duration(hours: 14))), // B 簇
      _p('b2', day.add(const Duration(hours: 15))),
      _p('b3', day.add(const Duration(hours: 16))),
      _p('b4', day.add(const Duration(hours: 17))),
      _p('s2', day.add(const Duration(hours: 19))), // 散图
      _p('s3', day.add(const Duration(hours: 20))), // 散图
    ];
    final rows = buildDayRows(photos, {
      'a1': 'A', 'a2': 'A', 'a3': 'A',
      'b1': 'B', 'b2': 'B', 'b3': 'B', 'b4': 'B',
    }).first.items.first.rows;
    expect(rows.map((r) => r.clusterId), ['B', 'A', null]); // 新→旧，散图垫底
    expect(rows[0].photos.map((p) => p.id), ['b4', 'b3', 'b2', 'b1']);
    expect(rows[2].photos.map((p) => p.id), ['s3', 's2', 's1']);
  });

  test('同簇被其他簇在时间上隔开仍归一行', () {
    final day = DateTime(2026, 9, 20);
    final photos = [
      _p('a1', day.add(const Duration(hours: 9))),
      _p('b1', day.add(const Duration(hours: 12))),
      _p('a2', day.add(const Duration(hours: 15))),
    ];
    final rows = buildDayRows(photos, {'a1': 'A', 'a2': 'A', 'b1': 'B'})
        .first.items.first.rows;
    // B 当天只有 1 张 → 散图行；A 两张一行。
    expect(rows.map((r) => r.clusterId), ['A', null]);
    expect(rows[0].photos.map((p) => p.id), ['a2', 'a1']);
    expect(rows[1].photos.map((p) => p.id), ['b1']);
  });

  test('当天单张的簇切片并入散图行（跨天另一张不影响当天判定）', () {
    final photos = [
      _p('d1', DateTime(2026, 9, 19, 10)), // c0001 在 9/19
      _p('d2', DateTime(2026, 9, 20, 15)), // c0001 在 9/20 仅此一张
    ];
    final month = buildDayRows(photos, {'d1': 'c0001', 'd2': 'c0001'}).first;
    expect(month.items.length, 2); // 两天各切一片
    expect(month.items.last.rows.single.clusterId, null); // 9/20 单张 → 散图行
    expect(month.items.first.rows.single.clusterId, null); // 9/19 同理
  });

  test('无散图则不追加散图行', () {
    final day = DateTime(2026, 9, 20);
    final photos = [
      _p('a1', day.add(const Duration(hours: 9))),
      _p('a2', day.add(const Duration(hours: 15))),
    ];
    final rows = buildDayRows(photos, {'a1': 'A', 'a2': 'A'})
        .first.items.first.rows;
    expect(rows.map((r) => r.clusterId), ['A']);
  });

  test('无时间照片落「未知时间」垫底；月份新→旧', () {
    final photos = [
      _p('old', DateTime(2026, 8, 1)),
      _p('new', DateTime(2026, 9, 1)),
      _p('nots', null),
    ];
    final months = buildDayRows(photos, const {});
    expect(months.map((m) => m.ym), ['2026年09月', '2026年08月', '未知时间']);
  });

  test('dayLabel：M月d日 周X（2026-01-01 为周四）', () {
    expect(dayLabel(DateTime(2026, 1, 1)), '1月1日 周四');
  });

  group('option e 按天低阈聚类行（vecOfPhoto 非空）', () {
    // 单位向量 @角度（dim 2）：两向量真余弦 = cos(夹角)。
    Float32List dir(double deg) {
      final r = deg * math.pi / 180.0;
      return Float32List.fromList([math.cos(r), math.sin(r)]);
    }

    final day = DateTime(2026, 9, 20);
    DateTime h(int hour) => day.add(Duration(hours: hour));

    test('≥0.45 入组成行（合成 id 非空）、<0.45 自立单张进散图垫底', () {
      final photos = [
        _p('c150', h(10)),
        _p('b60', h(11)),
        _p('a0', h(12)), // 最新
      ];
      final rows = buildDayRows(photos, const {}, vecOfPhoto: {
        'a0': dir(0),
        'b60': dir(60),
        'c150': dir(150),
      }).first.items.first.rows;
      // a0↔b60 cos60°=0.5 ≥0.45 入组；c150 对质心(30°) cos120°=-0.5
      // 自立新组 → 单张 → 散图行垫底。
      expect(rows.length, 2);
      expect(rows[0].clusterId, 'd#${dayLabel(day)}#0'); // 合成 id 非空 → 行距 4
      expect(rows[0].photos.map((p) => p.id), ['a0', 'b60']); // 行内新→旧
      expect(rows[1].clusterId, isNull); // 散图行 → 行距 12（album_page gap 消费）
      expect(rows[1].photos.map((p) => p.id), ['c150']);
    });

    test('质心=成员运行均值：入组判定对质心而非首张', () {
      final photos = [_p('p65', h(10)), _p('p60', h(11)), _p('p0', h(12))];
      final rows = buildDayRows(photos, const {}, vecOfPhoto: {
        'p0': dir(0),
        'p60': dir(60),
        'p65': dir(65),
      }).first.items.first.rows;
      // p0↔p60 cos=0.5 入组 → 质心 30°；p65 对质心 cos35°≈0.82 ≥0.45 入组
      //（对首张 p0 仅 0.42 <0.45——若逐对比 leader 会误拒，此断言锁运行均值）。
      expect(rows.length, 1);
      expect(rows.single.photos.map((p) => p.id), ['p0', 'p60', 'p65']);
    });

    test('扫描序（桶内新→旧）驱动分组；同输入两次全等（确定性）', () {
      final vecs = {
        'p0': dir(0),
        'p30': dir(30),
        'p60': dir(60),
        'p90': dir(90),
      };
      // 序1（新→旧 = p30,p60,p90,p0）：质心漂移链式全并入 → 一行。
      final photos1 = [_p('p0', h(0)), _p('p90', h(6)), _p('p60', h(12)), _p('p30', h(18))];
      final rows1 =
          buildDayRows(photos1, const {}, vecOfPhoto: vecs).first.items.first.rows;
      // 序2（新→旧 = p0,p90,p30,p60）：0°/90° 先分两簇 → 两行。
      final photos2 = [_p('p60', h(0)), _p('p30', h(6)), _p('p90', h(12)), _p('p0', h(18))];
      final rows2 =
          buildDayRows(photos2, const {}, vecOfPhoto: vecs).first.items.first.rows;
      expect(rows1.map((r) => r.photos.map((p) => p.id)), [
        ['p30', 'p60', 'p90', 'p0'],
      ]);
      expect(rows2.map((r) => r.photos.map((p) => p.id)), [
        ['p0', 'p30'],
        ['p90', 'p60'],
      ]);
      // 行序=组建序（最新在前）；seq 递增。
      expect(rows2[0].clusterId, 'd#${dayLabel(day)}#0');
      expect(rows2[1].clusterId, 'd#${dayLabel(day)}#1');
      // 确定性：同输入两次全等。
      final rows1b = buildDayRows(photos1, const {}, vecOfPhoto: vecs)
          .first
          .items
          .first
          .rows;
      expect(
        rows1b.map((r) => [r.clusterId, ...r.photos.map((p) => p.id)]),
        rows1.map((r) => [r.clusterId, ...r.photos.map((p) => p.id)]),
      );
    });

    test('无向量照片进散图行', () {
      final photos = [_p('nv', h(12)), _p('v1', h(11)), _p('v2', h(10))];
      final rows = buildDayRows(photos, const {}, vecOfPhoto: {
        'v1': dir(0),
        'v2': dir(30),
      }).first.items.first.rows;
      expect(rows.length, 2);
      expect(rows[0].clusterId, isNotNull);
      expect(rows[0].photos.map((p) => p.id), ['v1', 'v2']); // cos30°≈0.87 入组
      expect(rows[1].clusterId, isNull);
      expect(rows[1].photos.map((p) => p.id), ['nv']);
    });

    test('维度不符（对桶内众数维度）视同无向量进散图', () {
      final photos = [_p('d4', h(12)), _p('a1', h(11)), _p('a2', h(10))];
      final rows = buildDayRows(photos, const {}, vecOfPhoto: {
        'a1': dir(0),
        'a2': dir(30),
        'd4': Float32List.fromList([1, 0, 0, 0]), // dim 4 ≠ 众数 2
      }).first.items.first.rows;
      expect(rows.length, 2);
      expect(rows[0].photos.map((p) => p.id), ['a1', 'a2']);
      expect(rows[1].clusterId, isNull);
      expect(rows[1].photos.map((p) => p.id), ['d4']);
    });

    test('未知时间桶恒走旧簇切片路径（真簇 id，非合成）', () {
      final photos = [
        _p('d1', DateTime(2026, 9, 19, 10)), // 有时间：向量路径单张 → 散图
        _p('n1', null),
        _p('n2', null),
      ];
      final months = buildDayRows(photos, {'n1': 'cX', 'n2': 'cX'}, vecOfPhoto: {
        'd1': dir(0),
        'n1': dir(0),
        'n2': dir(0),
      });
      expect(months.first.items.single.rows.single.clusterId, isNull);
      // 未知时间桶：旧路径——同簇 2 张成行，真簇 id；向量在场也不参与。
      final unknown = months.last;
      expect(unknown.ym, '未知时间');
      expect(unknown.items.single.rows.single.clusterId, 'cX');
      expect(unknown.items.single.rows.single.photos.map((p) => p.id),
          ['n1', 'n2']); // 双 null 时间 tie 按 id
    });

    test('vecOfPhoto 空 map → 旧簇切片路径行为不变', () {
      final photos = [_p('a1', h(9)), _p('a2', h(15))];
      final rowsEmpty = buildDayRows(photos, {'a1': 'A', 'a2': 'A'},
          vecOfPhoto: {})
          .first
          .items
          .first
          .rows;
      final rowsNull =
          buildDayRows(photos, {'a1': 'A', 'a2': 'A'}).first.items.first.rows;
      expect(rowsEmpty.map((r) => r.clusterId), ['A']);
      expect(rowsEmpty.map((r) => r.clusterId), rowsNull.map((r) => r.clusterId));
    });
  });
}
