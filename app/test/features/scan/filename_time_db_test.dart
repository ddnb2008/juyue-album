import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/filename_time.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase appDb;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('filename_time_db_test');
    appDb = AppDatabase.openAt(File('${tmp.path}/test.db'));
  });

  tearDown(() {
    appDb.close();
    tmp.deleteSync(recursive: true);
  });

  test('recoverFilenameTimes: mtime+wx_camera 名恢复，其余原样，幂等', () {
    // Insert 3 rows: 1 mtime+wx_camera, 1 mtime+plain, 1 exif
    final wxId = 'test_wx_001';
    final wxTime = DateTime(2024, 1, 15, 10, 30, 45);
    final wxFileName = 'wx_camera_${wxTime.millisecondsSinceEpoch}.jpg';

    appDb.photoMeta.upsert(PhotoMeta(
      id: wxId,
      path: '/storage/emulated/0/DCIM/$wxFileName',
      sha256: 'sha_wx',
      modality: MediaModality.photo,
      timeSource: TimeSource.mtime,
      exifTime: null,
      fileName: wxFileName,
      kind: 'image',
      width: 100,
      height: 100,
    ));

    final plainId = 'test_plain_002';
    appDb.photoMeta.upsert(PhotoMeta(
      id: plainId,
      path: '/storage/emulated/0/DCIM/random.jpg',
      sha256: 'sha_plain',
      modality: MediaModality.photo,
      timeSource: TimeSource.mtime,
      exifTime: null,
      fileName: 'random.jpg',
      kind: 'image',
      width: 100,
      height: 100,
    ));

    final exifId = 'test_exif_003';
    final exifTime = DateTime(2024, 2, 20, 14, 20, 30);
    appDb.photoMeta.upsert(PhotoMeta(
      id: exifId,
      path: '/storage/emulated/0/DCIM/exif_photo.jpg',
      sha256: 'sha_exif',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: exifTime,
      fileName: 'exif_photo.jpg',
      kind: 'image',
      width: 100,
      height: 100,
    ));

    // First call: should recover 1 row (wx_camera)
    final count1 = recoverFilenameTimes(appDb);
    expect(count1, 1, reason: 'First call should recover wx_camera row');

    // Verify wx row recovered
    final wxRow = appDb.photoMeta.findById(wxId);
    expect(wxRow, isNotNull);
    expect(wxRow!.exifTime, wxTime, reason: 'wx exifTime should be recovered');
    expect(wxRow.timeSource, TimeSource.fnTs, reason: 'wx timeSource should be fnTs');

    // Verify plain row unchanged
    final plainRow = appDb.photoMeta.findById(plainId);
    expect(plainRow, isNotNull);
    expect(plainRow!.timeSource, TimeSource.mtime, reason: 'plain row should remain mtime');

    // Verify exif row unchanged
    final exifRow = appDb.photoMeta.findById(exifId);
    expect(exifRow, isNotNull);
    expect(exifRow!.timeSource, TimeSource.exif, reason: 'exif row should remain exif');
    expect(exifRow.exifTime, exifTime, reason: 'exif exifTime should be original');

    // Second call: should be idempotent (0 rows)
    final count2 = recoverFilenameTimes(appDb);
    expect(count2, 0, reason: 'Second call should recover 0 (already done)');
  });
}