library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/album/memories.dart';

PhotoMeta meta(String id, DateTime? t) => PhotoMeta(
    id: id, path: '/$id.jpg', sha256: 's-$id', dirName: 'Camera',
    fileName: '$id.jpg', modality: MediaModality.photo,
    mediaSource: MediaSource.camera, textDominant: false,
    timeSource: t == null ? TimeSource.none : TimeSource.exif,
    exifTime: t);

void main() {
  final now = DateTime(2026, 10, 8);

  test('命中：严格同日优先，±3 天照片不外溢（C 案分支一）', () {
    final all = [
      meta('hit', DateTime(2025, 10, 8)),
      meta('edge', DateTime(2025, 10, 11)), // 附近有图但同日非空→不得带出
      meta('miss', DateTime(2025, 10, 20)),
      meta('far', DateTime(2023, 5, 1)),
    ];
    final r = memoriesOf(all, now: now);
    expect(r, hasLength(1));
    expect(r.first.yearsAgo, 1);
    expect(r.first.photos.map((m) => m.id).toSet(), {'hit'});
    expect(r.first.usedNearbyFallback, isFalse);
  });

  test('回退：同日为空才取 ±3 天且标记披露（C 案分支二）', () {
    final all = [
      meta('lo', DateTime(2025, 10, 5)), // ±3 天左边界（含）
      meta('hi', DateTime(2025, 10, 11)), // ±3 天右边界（含）
      meta('out', DateTime(2025, 10, 12)), // 窗口外（不含）
      meta('far', DateTime(2023, 5, 1)),
    ];
    final r = memoriesOf(all, now: now);
    expect(r, hasLength(1));
    expect(r.first.photos.map((m) => m.id).toSet(), {'lo', 'hi'});
    expect(r.first.usedNearbyFallback, isTrue);
  });

  test('空态：同日与 ±3 天都无照片不产组（C 案分支三）', () {
    final r = memoriesOf([
      meta('out', DateTime(2025, 10, 12)),
      meta('today', now),
    ], now: now);
    expect(r, isEmpty);
  });

  test('多年命中各自成组，按年份近到远', () {
    final all = [
      meta('a', DateTime(2025, 10, 8)),
      meta('b', DateTime(2024, 10, 9)),
      meta('c', DateTime(2023, 10, 7)),
    ];
    final r = memoriesOf(all, now: now);
    expect(r.map((g) => g.yearsAgo), [1, 2, 3]);
  });

  test('exifTime 为 null 的行不参与；无命中返回空', () {
    expect(memoriesOf([meta('n', null)], now: now), isEmpty);
  });

  test('2 月 29 日锚点非闰年回退 2/28 不抛异常（预审 M2）', () {
    final r = memoriesOf([meta('x', DateTime(2026, 2, 28))],
        now: DateTime(2028, 2, 29));
    // now=闰年 2/29：y=1 锚 2027-02-29 非法→回退 2027-02-28；y=2 锚
    // 2026-02-29→回退 2026-02-28，命中 x。锁「不抛异常且返回 List」。
    expect(r, isA<List<MemoryGroup>>());
  });
}
