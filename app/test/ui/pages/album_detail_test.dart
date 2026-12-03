import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/pages/album_detail_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

void main() {
  group('AlbumDetailPage', () {
    test('albumDetailProvider 返回相册名和照片ID列表', () async {
      final tmp = Directory.systemTemp.createTempSync('album_detail_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      final albumId = db.userAlbum.createAlbum('我的相册');
      final photoIds = ['p1', 'p2', 'p3'];
      for (final id in photoIds) {
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 's-$id',
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: DateTime(2026, 7, 16)));
      }
      db.userAlbum.addToAlbum(albumId, photoIds);

      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
        ],
      );

      final result = await container.read(albumDetailProvider(albumId).future);
      expect(result.$1, '我的相册');
      expect(result.$2, photoIds);

      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('albumNameById 返回 null 对于不存在的相册', () {
      final tmp = Directory.systemTemp.createTempSync('album_name_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      expect(db.userAlbum.albumNameById('nonexistent'), isNull);

      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('albumPhotoIds 按拍摄时间降序返回照片ID（不同日期）', () {
      final tmp = Directory.systemTemp.createTempSync('album_photo_ids_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      final albumId = db.userAlbum.createAlbum('相册');
      // 三张不同日期的照片（2026-07-16, 2026-07-15, 2026-07-14）
      final photos = [
        ('photo_early', DateTime(2026, 7, 14)),
        ('photo_mid', DateTime(2026, 7, 15)),
        ('photo_late', DateTime(2026, 7, 16)),
      ];
      for (final (id, time) in photos) {
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 's-$id',
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: time));
      }
      // 添加顺序是 early → mid → late，但期望返回顺序是 late → mid → early（DESC）
      db.userAlbum.addToAlbum(albumId, photos.map((p) => p.$1).toList());

      final result = db.userAlbum.albumPhotoIds(albumId);
      // 最新在前：late → mid → early
      expect(result, equals(['photo_late', 'photo_mid', 'photo_early']));

      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('albumPhotoIds 相同时戳按添加顺序（rowid兜底）', () {
      final tmp = Directory.systemTemp.createTempSync('album_photo_ids_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      final albumId = db.userAlbum.createAlbum('相册');
      final photoIds = ['photo_a', 'photo_b', 'photo_c'];
      for (final id in photoIds) {
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 's-$id',
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: DateTime(2026, 7, 16)));
      }
      db.userAlbum.addToAlbum(albumId, photoIds);

      final result = db.userAlbum.albumPhotoIds(albumId);
      expect(result, equals(photoIds));

      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('albumPhotoIds 无拍摄时间的照片排末尾（NULLS LAST）', () {
      final tmp = Directory.systemTemp.createTempSync('album_photo_ids_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      final albumId = db.userAlbum.createAlbum('相册');
      // 两张有日期，两张无日期
      db.photoMeta.upsert(PhotoMeta(
          id: 'photo_date1',
          path: '/tmp/photo_date1.jpg',
          sha256: 's-date1',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
      db.photoMeta.upsert(PhotoMeta(
          id: 'photo_date2',
          path: '/tmp/photo_date2.jpg',
          sha256: 's-date2',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 15)));
      db.photoMeta.upsert(PhotoMeta(
          id: 'photo_null1',
          path: '/tmp/photo_null1.jpg',
          sha256: 's-null1',
          modality: MediaModality.photo,
          timeSource: TimeSource.mtime));
      db.photoMeta.upsert(PhotoMeta(
          id: 'photo_null2',
          path: '/tmp/photo_null2.jpg',
          sha256: 's-null2',
          modality: MediaModality.photo,
          timeSource: TimeSource.mtime));

      // 添加顺序：date1, null1, date2, null2
      db.userAlbum.addToAlbum(albumId, ['photo_date1', 'photo_null1', 'photo_date2', 'photo_null2']);

      final result = db.userAlbum.albumPhotoIds(albumId);
      // 有日期的按DESC排前面（date1 > date2），无日期的按rowid排后面（null1 < null2）
      expect(result, equals(['photo_date1', 'photo_date2', 'photo_null1', 'photo_null2']));

      db.close();
      tmp.deleteSync(recursive: true);
    });
  });
}