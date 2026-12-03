/// 活跃日事件模型测试（事件模型重构 2026-09-24，模型定义见 plan 头）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/events/density_segments.dart';

void main() {
  List<(String, DateTime?, String, String?)> burst(
      String prefix, DateTime day, int n, int startHour,
      {String src = 'camera'}) {
    return [
      for (var i = 0; i < n; i++)
        ('$prefix$i', day.add(Duration(hours: startHour + i)), src, null),
    ];
  }

  test('跨簇吸收：同日两簇进同一段（青岛模型）', () {
    final photos = [
      ...burst('a', DateTime(2026, 7, 15), 5, 10),
      ...burst('b', DateTime(2026, 7, 15), 5, 16),
    ];
    final res = segmentEvents(
      photoInputs: photos,
      clusterOf: (p) => p.startsWith('a') ? 'ca' : 'cb',
      minDayPhotos: 4,
    );
    expect(res.segments.length, 1);
    expect(res.segments.single.members.length, 10);
  });

  test('相邻活跃日连接、隔天活跃日不连（用户心智核心）', () {
    // 15/16 相邻 → 一段；18 隔 17（17 非活跃日）→ 独立段。
    final photos = [
      ...burst('a', DateTime(2026, 7, 15), 5, 10),
      ...burst('b', DateTime(2026, 7, 16), 5, 10),
      ...burst('c', DateTime(2026, 7, 18), 5, 10),
    ];
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.segments.length, 2);
    expect(res.segments.first.members.length, 10);
  });

  test('单爆发日成段（≥minDay）', () {
    final photos = burst('a', DateTime(2026, 11, 28), 35, 8);
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.segments.length, 1);
    expect(res.segments.single.members.length, 35);
  });

  test('minDay 门槛：3 张的散日不成段 → stray', () {
    final photos = burst('a', DateTime(2026, 7, 1), 3, 10);
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.segments, isEmpty);
    expect(res.strayIds, hasLength(3));
  });

  test('边界吸收：段尾次日的低产日照片归入段（青岛 7-17 心智）', () {
    final photos = [
      ...burst('a', DateTime(2026, 7, 15), 5, 10),
      ...burst('b', DateTime(2026, 7, 16), 5, 10),
      ...burst('t', DateTime(2026, 7, 17), 2, 9), // 尾巴 2 张 < minDay
    ];
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.segments.length, 1);
    expect(res.segments.single.members.length, 12); // 5+5+2 全吸收
    expect(res.strayIds, isEmpty);
  });

  test('fn_ts 侧门：saved 文件名时间戳采信 → 参与当日计数', () {
    final photos = [
      ('s1', null, 'saved', '微信图片_20260827211613.jpg'),
      ('s2', DateTime(2026, 8, 27, 21, 16), 'camera', null),
      ('s3', DateTime(2026, 8, 27, 22), 'camera', null),
      ('s4', DateTime(2026, 8, 27, 23), 'camera', null),
      ('s5', null, 'saved', '微信图片_20260827211500.jpg'),
    ];
    final res = segmentEvents(
      photoInputs: photos,
      clusterOf: (p) => 'c',
      minDayPhotos: 4,
      mtimeOf: (pid) => DateTime(2026, 8, 27, 21, 16),
    );
    expect(res.segments.length, 1);
    final fnCnt = res.segments.single.members
        .where((m) => m.timeSrc == 'fn_ts').length;
    expect(fnCnt, 2);
  });

  test('无任何可信时间 → noTimeIds', () {
    final photos = [('s1', null, 'saved', 'IMG_1234.jpg')];
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.noTimeIds, ['s1']);
  });

  test('段内主簇 = 成员最多的簇（平票取时间先见）', () {
    final photos = [
      ...burst('a', DateTime(2026, 7, 1), 5, 10),
      ...burst('b', DateTime(2026, 7, 1), 2, 20),
    ];
    final res = segmentEvents(
      photoInputs: photos,
      clusterOf: (p) => p.startsWith('a') ? 'ca' : 'cb',
      minDayPhotos: 4,
    );
    expect(res.segments.single.dominantClusterId, 'ca');
  });

  test('相邻段共享吸收日不重叠：归先处理段', () {
    // 21-24 每日4张（活跃）、25 两张（非活跃）、26-27 每日4张（活跃）
    // → 段A=[21..25]（吸收尾巴25），段B=[26..27]（25已被占不再吸收）。
    final photos = [
      for (var d = 21; d <= 24; d++) ...burst('a$d', DateTime(2026, 7, d), 4, 10),
      ...burst('t', DateTime(2026, 7, 25), 2, 10),
      for (var d = 26; d <= 27; d++) ...burst('b$d', DateTime(2026, 7, d), 4, 10),
    ];
    final res = segmentEvents(
        photoInputs: photos, clusterOf: (p) => 'c', minDayPhotos: 4);
    expect(res.segments.length, 2);
    expect(res.segments.first.members.length, 18); // 4*4+2（含吸收的25日）
    expect(res.segments.last.members.length, 8);   // 26-27，不含25
    final all = [for (final s in res.segments) ...s.members.map((m) => m.photoId)];
    expect(all.toSet().length, all.length); // 无重复成员
  });
}
