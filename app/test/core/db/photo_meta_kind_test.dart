import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'dart:io';

void main() {
  test('PhotoMeta kind field defaults to image', () {
    final meta = PhotoMeta(
      id: 'test',
      path: '/test.jpg',
      sha256: 'abc',
      modality: MediaModality.photo,
    );
    expect(meta.kind, equals('image'));
  });

  test('PhotoMeta kind field can be set to video', () {
    final meta = PhotoMeta(
      id: 'test',
      path: '/test.mp4',
      sha256: 'video:test',
      modality: MediaModality.photo,
      kind: 'video',
    );
    expect(meta.kind, equals('video'));
  });

  test('photo_meta table has kind column after migration', () {
    // Create a temporary database file
    final tempFile = File(
        '${Directory.systemTemp.createTempSync('kindcol').path}/album.db');

    try {
      final db = AppDatabase.openAt(tempFile);
      // Verify schema version >= 29
      expect(AppDatabase.schemaVersion, greaterThanOrEqualTo(29));

      // Verify kind column exists
      final cols = db.db
          .select('PRAGMA table_info(photo_meta)')
          .map((r) => r['name'] as String)
          .toSet();
      expect(cols.contains('kind'), isTrue);

      db.close();
    } finally {
      if (tempFile.existsSync()) {
        tempFile.deleteSync(recursive: true);
      }
    }
  });

  test('photo_meta upsert updates kind on conflict', () {
    final tempFile = File(
        '${Directory.systemTemp.createTempSync('kindcol').path}/album.db');

    try {
      final db = AppDatabase.openAt(tempFile);
      final dao = PhotoMetaDao(db.db);

      // Insert initial photo with kind='image'
      final meta1 = PhotoMeta(
        id: 'test-video',
        path: '/test.mp4',
        sha256: 'sha256:video_v1',
        modality: MediaModality.photo,
        kind: 'image',
      );
      dao.upsert(meta1);

      // Verify initial insert
      var found = dao.findById('test-video');
      expect(found, isNotNull);
      expect(found!.kind, equals('image'));
      expect(found.sha256, equals('sha256:video_v1'));

      // Upsert with kind='video' and different sha256
      final meta2 = PhotoMeta(
        id: 'test-video',
        path: '/test.mp4',
        sha256: 'sha256:video_v2',
        modality: MediaModality.photo,
        kind: 'video',
      );
      dao.upsert(meta2);

      // Verify conflict-update corrected kind and sha256
      found = dao.findById('test-video');
      expect(found, isNotNull);
      expect(found!.kind, equals('video'));
      expect(found.sha256, equals('sha256:video_v2'));

      db.close();
    } finally {
      if (tempFile.existsSync()) {
        tempFile.deleteSync(recursive: true);
      }
    }
  });
}