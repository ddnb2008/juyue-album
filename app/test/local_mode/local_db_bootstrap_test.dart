import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_full_vec_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('local_db_bootstrap_test_');
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('OcrFullVecDao dimension parameterization', () {
    late Database sqliteDb;
    late File dbFile;

    setUp(() {
      dbFile = File(p.join(tempDir.path, 'test_ocr_dim.db'));
      sqliteDb = sqlite3.open(dbFile.path);
      sqliteDb.execute('PRAGMA journal_mode = WAL;');
      // Create ocr_full_vec table (schema v14)
      sqliteDb.execute('''
        CREATE TABLE IF NOT EXISTS ocr_full_vec (
          photo_id TEXT PRIMARY KEY,
          vec BLOB NOT NULL,
          created_at INTEGER NOT NULL
        )
      ''');
    });

    tearDown(() {
      sqliteDb.close();
    });

    test('expectedDim:768 writes 768-dim BLOB and reads back bit-identical', () {
      final dao = OcrFullVecDao(sqliteDb, expectedDim: 768);

      // Create 768-dim vector
      final vec768 = Float32List(768);
      for (int i = 0; i < 768; i++) {
        vec768[i] = i * 0.001;
      }

      // Write
      dao.upsert('photo_001', vec768);

      // Read back
      final loaded = dao.load('photo_001');
      expect(loaded, isNotNull);
      expect(loaded!.length, equals(768));

      // Bit-identical
      for (int i = 0; i < 768; i++) {
        expect(loaded[i], equals(vec768[i]));
      }
    });

    test('default expectedDim=1024 zero regression', () {
      final dao = OcrFullVecDao(sqliteDb); // default 1024

      // Create 1024-dim vector
      final vec1024 = Float32List(1024);
      for (int i = 0; i < 1024; i++) {
        vec1024[i] = i * 0.0001;
      }

      // Write
      dao.upsert('photo_002', vec1024);

      // Read back
      final loaded = dao.load('photo_002');
      expect(loaded, isNotNull);
      expect(loaded!.length, equals(1024));

      // Bit-identical
      for (int i = 0; i < 1024; i++) {
        expect(loaded[i], equals(vec1024[i]));
      }
    });

    test('loadAll returns all vectors with correct dimensions', () {
      final dao = OcrFullVecDao(sqliteDb, expectedDim: 768);

      final vec1 = Float32List(768)..fillRange(0, 768, 1.0);
      final vec2 = Float32List(768)..fillRange(0, 768, 2.0);

      dao.upsert('p1', vec1);
      dao.upsert('p2', vec2);

      final all = dao.loadAll();
      expect(all.length, equals(2));
      expect(all['p1']!.length, equals(768));
      expect(all['p2']!.length, equals(768));
      expect(all['p1']!.first, equals(1.0));
      expect(all['p2']!.first, equals(2.0));
    });
  });

  group('Two DBs coexist (physical isolation)', () {
    test('cloud and local DBs in separate temp dirs, mutual isolation', () {
      // Create two separate DBs in different directories
      final cloudDir = Directory(p.join(tempDir.path, 'cloud'));
      final localDir = Directory(p.join(tempDir.path, 'local'));
      cloudDir.createSync(recursive: true);
      localDir.createSync(recursive: true);

      final cloudDbFile = File(p.join(cloudDir.path, 'album.db'));
      final localDbFile = File(p.join(localDir.path, 'album_local_egg2.db'));

      // Open both
      final cloudDb = AppDatabase.openAt(cloudDbFile);
      final localDb = AppDatabase.openAt(localDbFile);

      // Write photo_meta row in cloud DB
      final cloudPhoto = PhotoMeta(
        id: 'cloud_photo_001',
        path: '/sdcard/cloud/photo1.jpg',
        sha256: 'cloud_sha_001',
        width: 1920,
        height: 1080,
        modality: MediaModality.photo,
        createdAt: DateTime.now(),
      );
      cloudDb.photoMeta.upsert(cloudPhoto);

      // Write photo_meta row in local DB
      final localPhoto = PhotoMeta(
        id: 'local_photo_001',
        path: '/sdcard/local/photo1.jpg',
        sha256: 'local_sha_001',
        width: 1280,
        height: 720,
        modality: MediaModality.photo,
        createdAt: DateTime.now(),
      );
      localDb.photoMeta.upsert(localPhoto);

      // Verify isolation: cloud row still in cloud DB
      final cloudRow = cloudDb.photoMeta.findById('cloud_photo_001');
      expect(cloudRow, isNotNull);
      expect(cloudRow!.id, equals('cloud_photo_001'));
      expect(cloudRow.sha256, equals('cloud_sha_001'));

      // Verify isolation: local row still in local DB
      final localRow = localDb.photoMeta.findById('local_photo_001');
      expect(localRow, isNotNull);
      expect(localRow!.id, equals('local_photo_001'));
      expect(localRow.sha256, equals('local_sha_001'));

      // Verify cross-contamination: cloud DB does NOT have local row
      final cloudCheckLocal = cloudDb.photoMeta.findById('local_photo_001');
      expect(cloudCheckLocal, isNull);

      // Verify cross-contamination: local DB does NOT have cloud row
      final localCheckCloud = localDb.photoMeta.findById('cloud_photo_001');
      expect(localCheckCloud, isNull);

      // Close both
      cloudDb.close();
      localDb.close();

      // Verify files exist separately
      expect(cloudDbFile.existsSync(), isTrue);
      expect(localDbFile.existsSync(), isTrue);
      expect(cloudDbFile.path != localDbFile.path, isTrue);
    });
  });
}
