// Test: enrich gate (charging/wifi) blocks production local enrich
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

  group('EnrichController gate behavior', () {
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

    test('T1: gate tripped (charging=false) → phase=gated, runner NOT called', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // DB filename should match ActiveModePrefs.dbFileName() for local mode
      // Local mode expects: album_local_egg2.db (space is always egg2 in v1)
      tempDir = Directory.systemTemp.createTempSync('enrich_gate_test_');
      dbFile = File('${tempDir.path}/album_local_egg2.db'); // Match expected name
      appDb = AppDatabase.openAt(dbFile);
      fakeRunner = _FakeLocalRunner();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, (call) async {
        if (call.method == 'check') {
          return {'charging': false, 'wifi': true};
        }
        return null;
      });

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => appDb),
      ]);
      addTearDown(container.dispose);

      final controller = container.read(enrichControllerProvider.notifier);
      controller.debugLocalRunner = fakeRunner;

      final result = await controller.start();

      expect(result, isEmpty);
      expect(controller.state.phase, EnrichPhase.gated);
      expect(fakeRunner.enrichOneCalls, isEmpty);
    });

    test('说谎镜 F1：门控挡下时不伪装成「完成」——管线据此落 error', () async {
      // 语义契约：gated 态由管线翻译成「已暂停：充电并连接 Wi-Fi 后自动
      // 继续」并**不**弹「照片整理完成」（stage_isolation 姊妹用例锁管线侧）。
      // 这里锁控制器侧的区分性：gated ≠ done。
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      tempDir = Directory.systemTemp.createTempSync('enrich_gate_f1_');
      dbFile = File('${tempDir.path}/album_local_egg2.db');
      appDb = AppDatabase.openAt(dbFile);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, (call) async {
        if (call.method == 'check') {
          return {'charging': false, 'wifi': false};
        }
        return null;
      });
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => appDb),
      ]);
      addTearDown(container.dispose);
      final controller = container.read(enrichControllerProvider.notifier);
      await controller.start();
      expect(controller.state.phase, isNot(EnrichPhase.done),
          reason: '一张没处理却报 done，管线就会弹「照片整理完成」');
    });

    test('T2: gate passes (charging=true, wifi=true) → runner called', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // DB filename should match ActiveModePrefs.dbFileName() for local mode
      tempDir = Directory.systemTemp.createTempSync('enrich_gate_test_');
      dbFile = File('${tempDir.path}/album_local_egg2.db'); // Match expected name
      appDb = AppDatabase.openAt(dbFile);
      fakeRunner = _FakeLocalRunner();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, (call) async {
        if (call.method == 'check') {
          return {'charging': true, 'wifi': true};
        }
        return null;
      });

      // Seed one photo meta (use video kind to avoid AssetEntity.fromId call)
      final photoId = 'test_photo_gate_pass';
      final thumbFile = File('${tempDir.path}/thumb.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]); // Fake JPEG header
      appDb.photoMeta.upsert(PhotoMeta(
        id: photoId,
        path: '/fake/path.jpg',
        sha256: 'fake_sha',
        modality: MediaModality.photo,
        kind: 'video',  // Use string 'video' to bypass AssetEntity.fromId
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

      expect(fakeRunner.enrichOneCalls, hasLength(1));
      expect(fakeRunner.enrichOneCalls.first, photoId);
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

  final List<String> enrichOneCalls = [];

  @override
  Future<LocalEnrichResult> enrichOne({
    int? width,
    int? height,
    required String photoId,
    required String imagePath,
  }) async {
    enrichOneCalls.add(photoId);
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