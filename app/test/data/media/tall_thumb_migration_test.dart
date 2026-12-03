import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/utils/img_hash.dart';
import 'package:juyue_album/core/utils/phash.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/data/media/tall_thumb_migration.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('runTallThumbMigration', () {
    late Directory testDir;
    late Directory thumbsDir;
    late Directory sourceDir;
    late AppDatabase db;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      testDir = await Directory.systemTemp.createTemp('migration_test_');
      thumbsDir = Directory(p.join(testDir.path, 'thumbs'))..createSync();
      sourceDir = Directory(p.join(testDir.path, 'sources'))..createSync();
      db = AppDatabase.openAt(File(p.join(testDir.path, 'test.db')));
    });

    tearDown(() async {
      db.close();
      if (await testDir.exists()) {
        await testDir.delete(recursive: true);
      }
    });

    /// Helper: create a synthetic tall image (1:6 ratio) and save to sourceDir
    Future<String> createTallSourceImage(String id, {int w = 180, int h = 1080}) async {
      final srcImg = img.Image(width: w, height: h);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          // Top region red, bottom region dark
          final inTop = y < 2 * w;
          final c = inTop ? 200 : 50;
          srcImg.setPixelRgb(x, y, c, 0, 0);
        }
      }
      final bytes = Uint8List.fromList(img.encodeJpg(srcImg, quality: 85));
      final path = p.join(sourceDir.path, '$id.jpg');
      await File(path).writeAsBytes(bytes);
      return path;
    }

    /// Helper: create a legacy (blurry) thumbnail for a tall image
    Future<void> createLegacyThumb(String id, int srcW, int srcH) async {
      // Legacy strategy: long-edge 512 preserve aspect ratio
      final scale = 512 / (srcW >= srcH ? srcW : srcH);
      final tw = (srcW * scale).round();
      final th = (srcH * scale).round();
      final legacyImg = img.Image(width: tw, height: th);
      // Fill with gray (simulating blurry downsample)
      for (var y = 0; y < th; y++) {
        for (var x = 0; x < tw; x++) {
          legacyImg.setPixelRgb(x, y, 128, 128, 128);
        }
      }
      final bytes = Uint8List.fromList(img.encodeJpg(legacyImg, quality: 85));
      await File(p.join(thumbsDir.path, '$id.jpg')).writeAsBytes(bytes);
    }

    /// Helper: insert a tall photo_meta row
    void insertTallRow(String id, int w, int h, String thumbPath,
        {String sha = 'sha_test', int? phash = 0, int? dhash = 0}) {
      final meta = PhotoMeta(
        id: id,
        path: 'test/$id.jpg',
        dirName: 'test',
        sha256: sha,
        thumbPath: thumbPath,
        phash: phash, // Legacy pHash (to be updated)
        dhash: dhash,
        exifTime: DateTime.now(),
        timeSource: TimeSource.exif,
        width: w,
        height: h,
        orientation: 1,
        modality: MediaModality.photo,
        createdAt: DateTime.now(),
        fileName: '$id.jpg',
      );
      db.photoMeta.upsert(meta);
    }

    test('a. Old-format thumb + tall row → after migration: file is 512×1024 AND pHash equals fresh-scan', () async {
      // Create source image
      final id = 'tall_001';
      final srcPath = await createTallSourceImage(id, w: 180, h: 1080);
      await createLegacyThumb(id, 180, 1080);
      insertTallRow(id, 180, 1080, p.join(thumbsDir.path, '$id.jpg'));

      // Run migration
      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async => assetId == id ? srcPath : null,
      );

      // Verify thumb file is 512×1024
      final thumbFile = File(p.join(thumbsDir.path, '$id.jpg'));
      expect(await thumbFile.exists(), isTrue);
      final thumbBytes = await thumbFile.readAsBytes();
      final decoded = img.decodeImage(thumbBytes);
      expect(decoded, isNotNull);
      expect(decoded!.width, 512);
      expect(decoded.height, 1024);

      // Verify pHash column updated to crop-basis value
      final row = db.photoMeta.findById(id);
      expect(row, isNotNull);
      expect(row!.phash, isNotNull);
      expect(row.phash, isNot(equals(0))); // Not the legacy placeholder

      // Verify pHash matches fresh-scan value (compute via pure-Dart path,
      // same as migration itself uses)
      final srcBytes = await File(srcPath).readAsBytes();
      final srcImg = img.decodeImage(srcBytes)!;
      final scaled = img.copyResize(srcImg, width: 512);
      final scaledBytes = Uint8List.fromList(img.encodeJpg(scaled, quality: 85));
      final freshThumb = await tallTopCropThumbFromScaled(
        scaled: scaledBytes,
        targetW: 512,
        targetH: 1024,
        orientation: 1,
      );
      final freshHash = computePhash(img.decodeImage(freshThumb)!);
      expect(row.phash, equals(freshHash));
    });

    test('b. Flag already set → zero action (no file rewrite, no DB write)', () async {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool('tall_thumb_crop_v2', true);

      final id = 'tall_002';
      final srcPath = await createTallSourceImage(id);
      await createLegacyThumb(id, 180, 1080);
      insertTallRow(id, 180, 1080, p.join(thumbsDir.path, '$id.jpg'));

      final rowBefore = db.photoMeta.findById(id);
      final phashBefore = rowBefore!.phash;
      final thumbMtimeBefore = (await File(p.join(thumbsDir.path, '$id.jpg')).stat()).modified;

      // Wait a bit to ensure mtime would change if rewritten
      await Future.delayed(const Duration(milliseconds: 100));

      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async => assetId == id ? srcPath : null,
      );

      final rowAfter = db.photoMeta.findById(id);
      final thumbMtimeAfter = (await File(p.join(thumbsDir.path, '$id.jpg')).stat()).modified;

      expect(rowAfter!.phash, equals(phashBefore));
      expect(thumbMtimeAfter, equals(thumbMtimeBefore));
    });

    test('b2. v1 旗标在位的设备不得跳过（v1 只算 phash，dhash 基准仍是整图）',
        () async {
      // 2026-10-17 批在 `tall_thumb_crop_v1` 旗标下跑过 phash-only 迁移。
      // 复用该旗标会让双算成为死代码，存量行永远是 phash=裁片/dhash=整图
      // 的混血，dedup stage1 双验静默漏并。换版 v2 后这类设备必须重入。
      //
      // fixture 用 f 的棋盘图：createTallSourceImage 的顶部 1:2 区是纯色，
      // 裁片基准 dhash 恒 0，与占位 0 无法区分（会假绿/假红）。
      final sp = await SharedPreferences.getInstance();
      await sp.setBool('tall_thumb_crop_v1', true);

      final id = 'tall_002b';
      const w = 100;
      const h = 400;
      final src = img.Image(width: w, height: h);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final top = ((x ~/ 10) + (y ~/ 20)) % 2 == 0;
          final c = (y < 2 * w ? top : !top) ? 220 : 25;
          src.setPixelRgb(x, y, c, 0, 0);
        }
      }
      final srcPath = p.join(sourceDir.path, '$id.jpg');
      await File(srcPath).writeAsBytes(img.encodeJpg(src, quality: 85));

      // 旧基准（整图缩放）的两列值，模拟 v1 迁移后设备的存量行。
      final legacy = img.copyResize(src, height: 512);
      final legacyBytes = img.encodeJpg(legacy, quality: 85);
      await File(p.join(thumbsDir.path, '$id.jpg')).writeAsBytes(legacyBytes);
      final oldDecoded = img.decodeImage(legacyBytes)!;
      final oldDhash = computeDhash(oldDecoded);
      insertTallRow(id, w, h, p.join(thumbsDir.path, '$id.jpg'),
          phash: computePhash(oldDecoded), dhash: oldDhash);

      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async => assetId == id ? srcPath : null,
      );

      expect(db.photoMeta.findById(id)!.dhash, isNot(equals(oldDhash)),
          reason: 'v1 设备必须重跑，dhash 需按裁片基准重算');
      expect(sp.getBool('tall_thumb_crop_v2'), isTrue,
          reason: '重跑完成后置位 v2 旗标');
    });

    test('c. No tall rows → zero action, flag set (trivial success)', () async {
      // Insert only normal-ratio rows
      insertTallRow('normal_001', 400, 300, 'dummy.jpg');
      insertTallRow('normal_002', 800, 600, 'dummy.jpg');

      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async => null,
      );

      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool('tall_thumb_crop_v2'), isTrue);
    });

    test('d. Simulated mid-failure → flag unset; second run completes → flag set', () async {
      final id1 = 'tall_003';
      final id2 = 'tall_004';
      final srcPath1 = await createTallSourceImage(id1);
      final srcPath2 = await createTallSourceImage(id2);
      await createLegacyThumb(id1, 180, 1080);
      await createLegacyThumb(id2, 180, 1080);
      insertTallRow(id1, 180, 1080, p.join(thumbsDir.path, '$id1.jpg'));
      insertTallRow(id2, 180, 1080, p.join(thumbsDir.path, '$id2.jpg'));

      // First run: id2 fails (resolver returns null)
      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async {
          if (assetId == id2) return null; // Simulate failure
          return assetId == id1 ? srcPath1 : null;
        },
      );

      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool('tall_thumb_crop_v2'), isNull); // Flag not set (null, not false)

      // Second run: both succeed
      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async {
          if (assetId == id1) return srcPath1;
          if (assetId == id2) return srcPath2;
          return null;
        },
      );

      expect(sp.getBool('tall_thumb_crop_v2'), isTrue); // Flag now set
    });

    test('e. Two rows sharing same sha, both tall → both migrated (reuse consistency)', () async {
      final id1 = 'tall_005';
      final id2 = 'tall_006';
      final sharedSha = 'sha_shared';
      final srcPath1 = await createTallSourceImage(id1);
      final srcPath2 = await createTallSourceImage(id2);
      await createLegacyThumb(id1, 180, 1080);
      await createLegacyThumb(id2, 180, 1080);
      insertTallRow(id1, 180, 1080, p.join(thumbsDir.path, '$id1.jpg'), sha: sharedSha);
      insertTallRow(id2, 180, 1080, p.join(thumbsDir.path, '$id2.jpg'), sha: sharedSha);

      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async {
          if (assetId == id1) return srcPath1;
          if (assetId == id2) return srcPath2;
          return null;
        },
      );

      final row1 = db.photoMeta.findById(id1);
      final row2 = db.photoMeta.findById(id2);
      expect(row1!.phash, isNotNull);
      expect(row2!.phash, isNotNull);
      expect(row1.phash, equals(row2.phash)); // Same sha → same pHash
    });

    test('f. 迁移同时重算 pHash 与 dHash，两列均为新 crop 基准', () async {
      final id = 'tall_hash_basis';
      const w = 100;
      const h = 400;
      final src = img.Image(width: w, height: h);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          // 顶部棋盘纹理、底部反相：crop 基准与整图缩放基准哈希必然不同。
          final top = ((x ~/ 10) + (y ~/ 20)) % 2 == 0;
          final c = (y < 2 * w ? top : !top) ? 220 : 25;
          src.setPixelRgb(x, y, c, 0, 0);
        }
      }
      final srcPath = p.join(sourceDir.path, '$id.jpg');
      await File(srcPath).writeAsBytes(img.encodeJpg(src, quality: 85));

      // 旧基准：整图按长边 512 缩放（灰度棋盘），DB 两列均存旧值。
      final legacy = img.copyResize(src, height: 512);
      final legacyBytes = img.encodeJpg(legacy, quality: 85);
      await File(p.join(thumbsDir.path, '$id.jpg')).writeAsBytes(legacyBytes);
      final oldDecoded = img.decodeImage(legacyBytes)!;
      final oldPhash = computePhash(oldDecoded);
      final oldDhash = computeDhash(oldDecoded);
      insertTallRow(
        id,
        w,
        h,
        p.join(thumbsDir.path, '$id.jpg'),
        phash: oldPhash,
        dhash: oldDhash,
      );

      await runTallThumbMigration(
        db: db,
        thumbsDir: thumbsDir,
        resolveFilePath: (assetId) async => assetId == id ? srcPath : null,
      );

      // 新基准：从迁移落盘的 JPEG 一次解码双算（preprocessor 新扫同口径）。
      final written = await File(p.join(thumbsDir.path, '$id.jpg')).readAsBytes();
      final decoded = img.decodeImage(written)!;
      final freshPhash = computePhash(decoded);
      final freshDhash = computeDhash(decoded);
      expect(oldPhash, isNot(equals(freshPhash)));
      expect(oldDhash, isNot(equals(freshDhash)));

      final row = db.photoMeta.findById(id)!;
      expect(row.phash, equals(freshPhash),
          reason: '迁移后 pHash 必须是 crop 基准（旧基准 $oldPhash）');
      expect(row.dhash, equals(freshDhash),
          reason: '迁移后 dHash 必须是 crop 基准（旧基准 $oldDhash）');
      expect(row.dhash, isNot(equals(oldDhash)));
      expect(File(p.join(thumbsDir.path, '$id.jpg.tmp')).existsSync(), isFalse);
    });

      });
}
