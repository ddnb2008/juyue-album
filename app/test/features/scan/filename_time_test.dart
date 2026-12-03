import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/scan/filename_time.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  test('13 位 epoch token：独立 token 直信，嵌中间/越界/位数错拒', () {
    final cases = <String, int?>{
      'wx_camera_1771323174019.jpg': 1771323174019, // 微信拍照
      'mmexport1773844209758.jpeg': 1773844209758,  // 微信导出
      'mmexport1773844209758.png': 1773844209758,
      'video_1771323174019.mp4': 1771323174019,
      'random_1771323174019_backup.jpg': null, // 13 位后面是 _ 不是 ./$，非独立 token
      'a_9999999999999.jpg': null, // 2286 年，越界拒
      'a_9000000000000.jpg': null, // 2255 年，越界拒
      'a_500000000000.jpg': null,  // 12 位不匹配
      'P1000201.jpg': null,
      '': null,
    };
    for (final e in cases.entries) {
      expect(trustedFilenameTimeMs(e.key), e.value, reason: e.key);
    }
  });

  test('日期型：IMG_/Screenshot_ 按本地时区换算 ms', () {
    final expectMs = DateTime(2026, 6, 20, 13, 6, 25).millisecondsSinceEpoch;
    expect(trustedFilenameTimeMs('IMG_20260620_130625.jpg'), expectMs);
    expect(trustedFilenameTimeMs('IMG_20260620_130625.jpeg'), expectMs);
    expect(trustedFilenameTimeMs('Screenshot_20260620-130625.png'), expectMs);
    expect(trustedFilenameTimeMs('IMG_19800101_000000.jpg'), null); // 年份窗外
    expect(trustedFilenameTimeMs('IMG_20990101_000000.jpg'), null);
  });

  test('shootTime getter：fnTs/exif 放行，mtime 返回 null', () {
    final testTime = DateTime(2026, 6, 20, 13, 6, 25);
    final fnTsMeta = PhotoMeta(
      id: 'test1',
      path: 'test.jpg',
      sha256: 'abc123',
      modality: MediaModality.photo,
      exifTime: testTime,
      timeSource: TimeSource.fnTs,
      kind: 'image',
    );
    expect(fnTsMeta.shootTime, testTime);

    final exifMeta = PhotoMeta(
      id: 'test2',
      path: 'test.jpg',
      sha256: 'abc123',
      modality: MediaModality.photo,
      exifTime: testTime,
      timeSource: TimeSource.exif,
      kind: 'image',
    );
    expect(exifMeta.shootTime, testTime);

    final mtimeMeta = PhotoMeta(
      id: 'test3',
      path: 'test.jpg',
      sha256: 'abc123',
      modality: MediaModality.photo,
      exifTime: testTime,
      timeSource: TimeSource.mtime,
      kind: 'image',
    );
    expect(mtimeMeta.shootTime, null);
  });
}