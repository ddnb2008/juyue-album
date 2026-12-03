import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState, IngestPhase, ingestControllerProvider;
import 'package:juyue_album/data/media/media_scanner.dart' show ScanResult;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('enrich mode routing (T12)', () {
    late File dbFile;
    Directory? tmpDir;
    late AppDatabase db;
    late bool enrichStartWasCalled;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('pipeline_gate_test');
      // N2 绊线：云端档使用真实文件名，避免旧 test.db 夹具被正确拒绝。
      dbFile = File('${tmpDir!.path}/album.db');
      db = AppDatabase.openAt(dbFile);
      enrichStartWasCalled = false;
    });

    tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

    ProviderContainer makeContainer({
      ActiveMode activeMode = ActiveMode.local,
    }) {
      SharedPreferences.setMockInitialValues({
        'active_mode': activeMode.name,
        'active_space': 'test_space',
      });

      // N2 绊线要求库名匹配档位；只对齐夹具构造，原门控断言保持不变。
      final expectedName = activeMode == ActiveMode.local
          ? 'album_local_egg2.db'
          : 'album.db';
      if (db.fileName != expectedName) {
        db.close();
        dbFile = File('${dbFile.parent.path}/$expectedName');
        db = AppDatabase.openAt(dbFile);
      }

      // Override enrichControllerProvider to track calls
      return ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(() => EnrichNotifierTest(
              onCallStart: () {
                enrichStartWasCalled = true;
              },
            )),
      ]);
    }

    // T21④：测试 1/测试 2 line-for-line 重复的测试体——共享 helper，两个 test
    // 保留（计数守恒，各传 activeMode 与断言 reason）。
    Future<void> runCloudEnrichGateCase(ActiveMode activeMode, String failReason) async {
      final c = makeContainer(activeMode: activeMode);
      addTearDown(c.dispose);

      // Create a real thumb file to avoid platform calls
      final thumbFile = File('${dbFile.parent.path}/thumb_p1.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]); // Fake JPEG header

      // Insert a photo with thumbPath set to avoid _healBrokenThumbs calling platform
      db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumbFile.path));

      final notifier = c.read(pipelineControllerProvider.notifier);

      // Run in try-catch to handle platform plugin errors from other stages
      try {
        await notifier.runIfNeeded();
      } catch (e) {
        // Expected: platform plugins missing in test (from _healBrokenThumbs or other stages)
      }

      expect(enrichStartWasCalled, isTrue, reason: failReason);
    }

    test('cloud enrich mode + local active → enrichController.start() called (RED-FIRST)', () async {
      // cloud enrich + ActiveMode.local
      // RED-FIRST: This should fail with T11 code (enrichStartWasCalled = false)
      // After T12 fix, enrichStartWasCalled should be true
      await runCloudEnrichGateCase(ActiveMode.local,
          'enrichController.start() should be called in local mode with cloud enrich');
    });

    test('cloud enrich mode + cloud active → enrichController.start() also called', () async {
      // cloud enrich + ActiveMode.cloud
      await runCloudEnrichGateCase(ActiveMode.cloud,
          'enrichController.start() should be called in cloud mode with cloud active');
    });
  });

  group('T6: scan-cancel -> auto-enrich gate', () {
    late File dbFile;
    Directory? tmpDir;
    late AppDatabase db;
    late bool enrichStartWasCalled;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('pipeline_gate_test_t6');
      // N2 绊线：云端档使用真实文件名，避免旧 test.db 夹具被正确拒绝。
      dbFile = File('${tmpDir!.path}/album.db');
      db = AppDatabase.openAt(dbFile);
      enrichStartWasCalled = false;
    });

    tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

    ProviderContainer makeContainer({IngestState? ingestState}) {
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });

      return ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(() => EnrichNotifierTest(
              onCallStart: () {
                enrichStartWasCalled = true;
              },
            )),
        ingestControllerProvider.overrideWith(() => IngestControllerTest(
              initialState: ingestState ?? const IngestState(),
            )),
      ]);
    }

    test('lastResult cancelled -> runIfNeeded returns false, no enrich call', () async {
      // Mock IngestState with cancelled lastResult
      final cancelledResult = ScanResult(
        processed: 100,
        skipped: 10,
        removed: 0,
        cancelled: true,
      );
      final c = makeContainer(ingestState: IngestState(
        phase: IngestPhase.done,
        lastResult: cancelledResult,
      ));
      addTearDown(c.dispose);

      // Insert a photo to make todo non-empty (would normally trigger enrich)
      final thumbFile = File('${dbFile.parent.path}/thumb_p1.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/tmp/p1.jpg',
        sha256: 'abc',
        modality: MediaModality.photo,
        thumbPath: thumbFile.path,
      ));

      final notifier = c.read(pipelineControllerProvider.notifier);
      final result = await notifier.runIfNeeded();

      // Gate should return false and NOT call enrich
      expect(result, isFalse, reason: 'runIfNeeded should return false when scan cancelled');
      expect(enrichStartWasCalled, isFalse, reason: 'enrichController.start() should NOT be called when scan cancelled');
    });

    test('processing-state cancelRequested -> cancelled propagation path', () async {
      // This test verifies the propagation from cancelRequested (processing state) to
      // cancelled (result state) happens in media_scanner, not here.
      // We test the consumption side: lastResult.cancelled=true gates enrich.

      // Setup: cancelled result from a previously cancelled scan
      final cancelledResult = ScanResult(
        processed: 50,
        skipped: 5,
        removed: 0,
        cancelled: true,
      );
      final c = makeContainer(ingestState: IngestState(
        phase: IngestPhase.done,
        lastResult: cancelledResult,
        // cancelRequested should be cleared after scan completes (as per ingest_controller.dart:306)
        cancelRequested: false,
      ));
      addTearDown(c.dispose);

      final ingestState = c.read(ingestControllerProvider);
      expect(ingestState.lastResult?.cancelled, isTrue,
          reason: 'lastResult.cancelled should be true from cancelled scan');
      expect(ingestState.cancelRequested, isFalse,
          reason: 'cancelRequested should be cleared after scan completion');

      // The gate should prevent enrich
      final notifier = c.read(pipelineControllerProvider.notifier);
      final result = await notifier.runIfNeeded();
      expect(result, isFalse);
      expect(enrichStartWasCalled, isFalse);
    });
  });
}

/// Test notifier that tracks start() calls
class EnrichNotifierTest extends EnrichController {
  final void Function() onCallStart;

  EnrichNotifierTest({required this.onCallStart});

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    onCallStart();
    // Return empty to simulate successful completion without platform dependencies
    return [];
  }
}

/// Test IngestController that returns a fixed initial state
class IngestControllerTest extends IngestController {
  final IngestState initialState;

  IngestControllerTest({required this.initialState});

  @override
  IngestState build() => initialState;
}