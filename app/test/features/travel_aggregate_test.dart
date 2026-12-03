/// B2 旅行判定 v2 单测（2026-09-24 反例迭代定稿：强度+主题双门槛）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/events/travel_aggregate.dart';

void main() {
  final d0 = DateTime(2026, 7, 15, 9);
  TravelCandidate seg(
    String name, {
    required int activeDays,
    required int minDayPhotos,
    required int scenicPct,
    String clusterId = 'cQingdao',
  }) =>
      TravelCandidate(
        eventKey: 'seg${d0.millisecondsSinceEpoch}',
        clusterId: clusterId,
        category: '风景',
        name: name,
        n: activeDays * minDayPhotos,
        start: d0,
        end: d0.add(Duration(days: activeDays)),
        activeDays: activeDays,
        minDayPhotos: minDayPhotos,
        scenicPct: scenicPct,
      );

  test('青岛形态过：三门槛全过 → 1 旅行，name 不含簇 id', () {
    final travels = aggregateTravels([
      seg('青岛海边', activeDays: 2, minDayPhotos: 20, scenicPct: 70),
    ]);
    expect(travels.length, 1);
    expect(travels.single.members.length, 1);
    expect(travels.single.name, '2026-0715 青岛海边');
    expect(travels.single.name.contains('cQingdao'), isFalse);
  });

  test('生日形态拒：活跃日 1（跨天强度不足）→ 0', () {
    expect(
      aggregateTravels([seg('生日聚会', activeDays: 1, minDayPhotos: 20, scenicPct: 70)]),
      isEmpty,
    );
  });

  test('多日低强度拒：最弱日 6 张 < 8 → 0', () {
    expect(
      aggregateTravels([seg('周末散步', activeDays: 2, minDayPhotos: 6, scenicPct: 70)]),
      isEmpty,
    );
  });

  test('多日无风景拒：风景占比 30% → 0', () {
    expect(
      aggregateTravels([seg('跟团游', activeDays: 2, minDayPhotos: 10, scenicPct: 30)]),
      isEmpty,
    );
  });

  test('边界：风景占比恰 50 过', () {
    final travels = aggregateTravels([
      seg('两日游', activeDays: 2, minDayPhotos: 10, scenicPct: 50),
    ]);
    expect(travels.length, 1);
  });
}
