import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/features/local_mode/local_model_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_enrich_fixture.dart';

/// FIX 4: EnrichController 本地档分发测试
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EnrichController dispatch', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;
    late FakeEggVisionEmbed fakeEmbed;
    late LocalEnrichRunner runner;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      fx = localEnrichFixture();
      photoTagDao = fx.photoTagDao;
      visualVecStore = fx.visualVecStore;
      fakeEmbed = fx.embed;
      runner = LocalEnrichRunner(
        embedder: fakeEmbed,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
      );
    });

    test('FIX 4.1: local mode + fake runner → writes photo_tag + visual_vec, no ocr_meta', () async {
      // Set mode to local
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // Create a photo meta
      final meta = PhotoMeta(
        id: 'test_photo_1',
        path: '/fake/path.jpg',
        sha256: 'fake_sha',
        modality: MediaModality.photo,
        thumbPath: '/fake/thumb.jpg',
        width: 100,
        height: 100,
      );

      // Simulate controller dispatch logic
      final mode = await ActiveModePrefs.current();
      expect(mode, ActiveMode.local);

      // Local mode uses visual_vec for done set
      final doneSet = visualVecStore.donePhotoIds();
      expect(doneSet, isEmpty);

      // Run enrichOne via runner
      final result = await runner.enrichOne(
        photoId: meta.id,
        imagePath: meta.path,
      );

      // Verify result
      expect(result.partial, isEmpty);
      expect(result.visualVec, isNotNull);
      expect(result.visualVec!.length, 768);
      expect(result.mainTag, isNotNull);
      expect(result.rawTags, isNotEmpty);

      // Verify DB writes
      final tagRow = photoTagDao.get(meta.id);
      expect(tagRow, isNotNull);
      expect(tagRow!.mainTag, result.mainTag);
      expect(tagRow.rawTags.length, result.rawTags.length);

      final vecRow = visualVecStore.get(meta.id);
      expect(vecRow, isNotNull);
      expect(vecRow!.length, 768);

      // Verify NO ocr_meta write (local mode doesn't write OCR)
      final ocrRows = fx.db.select('SELECT COUNT(*) as c FROM ocr_meta').first;
      expect(ocrRows['c'], 0);
    });

    test('FIX 4.2: local mode + partial result → no vec row, stays todo', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // Create a failing embedder
      final failingEmbed = FakeEggVisionEmbed()..shouldFail = true;
      final failingRunner = LocalEnrichRunner(
        embedder: failingEmbed,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
      );

      final meta = PhotoMeta(
        id: 'test_photo_fail',
        path: '/fake/path.jpg',
        sha256: 'fake_sha',
        modality: MediaModality.photo,
        thumbPath: '/fake/thumb.jpg',
      );

      // Run enrichOne
      final result = await failingRunner.enrichOne(
        photoId: meta.id,
        imagePath: meta.path,
      );

      // Verify partial failure
      expect(result.partial, contains('vis:embed'));
      expect(result.visualVec, isNull);

      // Verify NO DB writes on failure
      final tagRow = photoTagDao.get(meta.id);
      expect(tagRow, isNull);

      final vecRow = visualVecStore.get(meta.id);
      expect(vecRow, isNull);

      // Verify stays in todo (not in done set)
      final doneSet = visualVecStore.donePhotoIds();
      expect(doneSet, isNot(contains(meta.id)));
    });

    test('FIX 4.3: cloud mode zero regression', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);

      final mode = await ActiveModePrefs.current();
      expect(mode, ActiveMode.cloud);

      // Cloud mode uses ocr_meta for done set (simulated)
      final ocrDone = <String>{'photo_already_done'};
      final metas = [
        PhotoMeta(
          id: 'photo_todo',
          path: '/fake/path.jpg',
          sha256: 'fake_sha',
          modality: MediaModality.photo,
          thumbPath: '/fake/thumb.jpg',
        ),
        PhotoMeta(
          id: 'photo_already_done',
          path: '/fake/path2.jpg',
          sha256: 'fake_sha2',
          modality: MediaModality.photo,
          thumbPath: '/fake/thumb2.jpg',
        ),
      ];

      final todo = computeEnrichTodo(metas: metas, ocrDone: ocrDone);
      expect(todo.length, 1);
      expect(todo[0].id, 'photo_todo');
    });

    test('FIX 4.4: local mode todo excludes photos with existing visual_vec', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // Pre-populate visual_vec for one photo
      visualVecStore.upsert('photo_has_vec', Float32List(768));

      final metas = [
        PhotoMeta(
          id: 'photo_no_vec',
          path: '/fake/path.jpg',
          sha256: 'fake_sha',
          modality: MediaModality.photo,
          thumbPath: '/fake/thumb.jpg',
        ),
        PhotoMeta(
          id: 'photo_has_vec',
          path: '/fake/path2.jpg',
          sha256: 'fake_sha2',
          modality: MediaModality.photo,
          thumbPath: '/fake/thumb2.jpg',
        ),
      ];

      // Local mode uses visual_vec for done set
      final doneSet = visualVecStore.donePhotoIds();
      expect(doneSet, contains('photo_has_vec'));
      expect(doneSet, isNot(contains('photo_no_vec')));

      final todo = computeEnrichTodo(metas: metas, ocrDone: doneSet);
      expect(todo.length, 1);
      expect(todo[0].id, 'photo_no_vec');
    });

    test('FIX 4.5: localModelPaths returns null when files missing, paths when present', () async {
      // Use a temp directory to avoid platform channel issues
      final tempDir = await Directory.systemTemp.createTemp('local_model_test');
      try {
        // Test 1: files missing → returns null
        final result1 = await localModelPaths(baseDir: tempDir);
        expect(result1, isNull);

        // Test 2: create files → returns paths
        // T26 完整性闸起，占位字节会被删并抛错。按清单尺寸稀疏写并用
        // shaOverrides 注入实际摘要，只为走到「返回路径」分支；本测试验的
        // 是分发路径，不是闸本身（闸有专门的 local_model_paths_integrity_test）。
        final space = await ActiveModePrefs.space();
        final modelDir = Directory('${tempDir.path}/models/${space.name}');
        await modelDir.create(recursive: true);
        final visionFile = File('${modelDir.path}/egg_vision_encoder_q4f16.onnx');
        final textFile = File('${modelDir.path}/model_q4f16.onnx');
        final shaOverrides = <String, String>{};
        for (final f in [visionFile, textFile]) {
          final raf = f.openSync(mode: FileMode.write);
          raf.truncateSync(modelManifest
              .firstWhere((a) => a.fileName == f.uri.pathSegments.last)
              .sizeBytes);
          raf.closeSync();
          shaOverrides[f.uri.pathSegments.last] =
              sha256.convert(f.readAsBytesSync()).toString();
        }

        final result2 =
            await localModelPaths(baseDir: tempDir, shaOverrides: shaOverrides);
        expect(result2, isNotNull);
        expect(result2!.vision, visionFile.path);
        expect(result2.text, textFile.path);
      } finally {
        await tempDir.delete(recursive: true);
      }
    });
  });
}
