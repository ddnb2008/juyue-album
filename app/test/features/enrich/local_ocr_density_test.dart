// Test: enrichOne receives width/height for local OCR density calculation
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('local OCR density width/height', () {
    const gateChannel = MethodChannel('album/gate');
    late Directory tempDir;
    late File dbFile;
    late AppDatabase appDb;
    late _FakeLocalRunner fakeRunner;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      fakeRunner = _FakeLocalRunner();
    });

    tearDown(() {
      appDb.db.close();
      tempDir.deleteSync(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, null);
    });

    test('enrichOne receives width/height from PhotoMeta', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      tempDir = Directory.systemTemp.createTempSync('local_ocr_density_');
      dbFile = File('${tempDir.path}/album_local_egg2.db');
      appDb = AppDatabase.openAt(dbFile);
      fakeRunner = _FakeLocalRunner();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, (call) async {
        if (call.method == 'check') {
          return {'charging': true, 'wifi': true};
        }
        return null;
      });

      // Seed one photo meta with specific width/height
      final photoId = 'test_photo_with_dims';
      final thumbFile = File('${tempDir.path}/thumb.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]); // Fake JPEG header
      appDb.photoMeta.upsert(PhotoMeta(
        id: photoId,
        path: '/fake/path.jpg',
        sha256: 'fake_sha',
        modality: MediaModality.photo,
        kind: 'video', // Use 'video' to bypass AssetEntity.fromId
        thumbPath: thumbFile.path,
        width: 100,
        height: 100,
      ));

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => appDb),
      ]);
      addTearDown(container.dispose);

      final controller = container.read(enrichControllerProvider.notifier);
      controller.debugLocalRunner = fakeRunner;

      await controller.start();

      // Verify enrichOne was called with correct width/height
      expect(fakeRunner.lastWidth, equals(100));
      expect(fakeRunner.lastHeight, equals(100));
      expect(controller.state.phase, EnrichPhase.done);
    });
  });
}

class _FakeLocalRunner extends LocalEnrichRunner {
  _FakeLocalRunner()
      : super(
          embedder: _FakeEmbed(),
          photoTagDao: PhotoTagDao(sqlite3.openInMemory()),
          visualVecStore: VecStore(sqlite3.openInMemory(), table: 'visual_vec'),
        );

  int? lastWidth;
  int? lastHeight;

  @override
  Future<LocalEnrichResult> enrichOne({
    int? width,
    int? height,
    required String photoId,
    required String imagePath,
  }) async {
    lastWidth = width;
    lastHeight = height;
    return const LocalEnrichResult(
      rawTags: [],
      mainTag: 0,
      visualVec: null,
      partial: [],
    );
  }
}

class _FakeEmbed extends EggVisionEmbed {
  _FakeEmbed() : super(visionModelPath: '', textModelPath: '');

  @override
  Future<Float32List> embed(String imagePath) async {
    return Float32List(768);
  }
}