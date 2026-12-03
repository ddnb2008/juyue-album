import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/album/memories.dart';

void main() {
  test('memoriesOf 单遍行为等价', () {
    final now = DateTime(2024, 6, 15);
    final photos = [
      PhotoMeta(
          id: 'p1', path: '/p1.jpg', sha256: 'x', exifTime: DateTime(2023, 6, 14),
          modality: MediaModality.photo), // 去年窗口
      PhotoMeta(
          id: 'p2', path: '/p2.jpg', sha256: 'y', exifTime: DateTime(2022, 6, 16),
          modality: MediaModality.photo), // 前年窗口
      PhotoMeta(
          id: 'p3', path: '/p3.jpg', sha256: 'z', exifTime: DateTime(2021, 6, 15),
          modality: MediaModality.photo), // 大前年
      PhotoMeta(
          id: 'p4', path: '/p4.jpg', sha256: 'w', exifTime: DateTime(2020, 6, 15),
          modality: MediaModality.photo), // 超出 maxYears
    ];
    final groups = memoriesOf(photos, now: now, maxYears: 3, windowDays: 3);
    expect(groups.length, 3);
    expect(groups[0].yearsAgo, 1);
    expect(groups[0].photos.length, 1);
    expect(groups[0].photos.first.id, 'p1');
  });
}