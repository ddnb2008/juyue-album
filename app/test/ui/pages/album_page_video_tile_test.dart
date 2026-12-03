// T2: video tile play badge + duration pill
// Unit test for formatDurationMs + widget test for _PhotoTile video rendering.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/pages/album_page.dart'
    show AlbumPage;
import 'package:juyue_album/ui/widgets/video_badge.dart'
    show formatDurationMs;
import 'package:juyue_album/ui/widgets/photo_image.dart';

PhotoMeta testMeta(String id, {String kind = 'image', int? durationMs}) =>
    PhotoMeta(
      id: id,
      path: '/$id.jpg',
      sha256: 's-$id',
      dirName: 'Camera',
      fileName: '$id.jpg',
      modality: MediaModality.photo,
      mediaSource: MediaSource.camera,
      textDominant: false,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 15),
      isFavorite: false,
      kind: kind,
      durationMs: durationMs,
    );

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // N2 绊线契约（2026-11-13）：prefs 空 mock=有效云缺省，期望文件名
    // album.db——夹具库须用同名，否则 _tryOpenDb 判「切档」误抛横幅
    // （其错误文案含全角冒号，会被本测试的时长药丸谓词误捕）。
    tmpDir = Directory.systemTemp.createTempSync('album_video_tile_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  group('formatDurationMs', () {
    test('null → empty', () {
      expect(formatDurationMs(null), '');
    });
    test('0 → empty', () {
      expect(formatDurationMs(0), '');
    });
    test('negative → empty', () {
      expect(formatDurationMs(-1000), '');
    });
    test('59s → 0:59', () {
      expect(formatDurationMs(59000), '0:59');
    });
    test('61s → 1:01', () {
      expect(formatDurationMs(61000), '1:01');
    });
    test('5m30s → 5:30', () {
      expect(formatDurationMs(330000), '5:30');
    });
    test('1h → 1:00:00', () {
      expect(formatDurationMs(3600000), '1:00:00');
    });
    test('1h5m6s → 1:05:06', () {
      expect(formatDurationMs(3906000), '1:05:06');
    });
  });

  group('_PhotoTile video rendering', () {
    testWidgets('video tile shows play icon and duration pill', (tester) async {
      db.photoMeta.upsert(
          testMeta('v1', kind: 'video', durationMs: 12000));

      final container = ProviderContainer(
        overrides: [
          permissionControllerProvider.overrideWith(
            () => FakePermissionController(),
          ),
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async {
            return db.photoMeta.listAll();
          }),
        ],
      );

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage()),
      ));

      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final photoImages = find.byType(PhotoImage);
      if (photoImages.evaluate().isEmpty) {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          if (photoImages.evaluate().isNotEmpty) break;
        }
      }

      expect(photoImages, findsWidgets,
          reason: 'Should find at least one PhotoImage after data loads');

      // Play icon should be present for video
      final playIcon = find.byIcon(Icons.play_circle_fill);
      expect(playIcon, findsOneWidget,
          reason: 'Video tile should show play icon');

      // Duration pill should show '0:12'
      expect(find.text('0:12'), findsOneWidget,
          reason: 'Duration pill should show formatted duration');

      // PipelineController's watchdog Timer.periodic (30s) is only cancelled by
      // container.dispose (ref.onDispose) - addTearDown runs too late, after the
      // binding's pending-timer check, so dispose here at end of the body.
      container.dispose();
    });

    testWidgets('photo tile does NOT show play icon', (tester) async {
      db.photoMeta.upsert(testMeta('p1', kind: 'image'));

      final container = ProviderContainer(
        overrides: [
          permissionControllerProvider.overrideWith(
            () => FakePermissionController(),
          ),
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async {
            return db.photoMeta.listAll();
          }),
        ],
      );

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage()),
      ));

      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final photoImages = find.byType(PhotoImage);
      if (photoImages.evaluate().isEmpty) {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          if (photoImages.evaluate().isNotEmpty) break;
        }
      }

      expect(photoImages, findsWidgets);

      // Play icon should NOT be present for photo
      final playIcon = find.byIcon(Icons.play_circle_fill);
      expect(playIcon, findsNothing,
          reason: 'Photo tile should NOT show play icon');

      // Same: dispose container at end of body to cancel the watchdog timer.
      container.dispose();
    });

    testWidgets('video with null durationMs shows play icon but no pill',
        (tester) async {
      db.photoMeta.upsert(testMeta('v2', kind: 'video', durationMs: null));

      final container = ProviderContainer(
        overrides: [
          permissionControllerProvider.overrideWith(
            () => FakePermissionController(),
          ),
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async {
            return db.photoMeta.listAll();
          }),
        ],
      );

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage()),
      ));

      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final photoImages = find.byType(PhotoImage);
      if (photoImages.evaluate().isEmpty) {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          if (photoImages.evaluate().isNotEmpty) break;
        }
      }

      expect(photoImages, findsWidgets);

      // Play icon should be present
      final playIcon = find.byIcon(Icons.play_circle_fill);
      expect(playIcon, findsOneWidget,
          reason: 'Video tile should show play icon even without duration');

      // Duration pill should NOT be present (null duration)
      // Check that no Container with text '0:00' or similar appears
      final durationTexts = find.byWidgetPredicate((widget) =>
          widget is Text &&
          widget.data != null &&
          widget.data!.contains(':') &&
          widget.data!.isNotEmpty);
      expect(durationTexts, findsNothing,
          reason: 'Null duration should not render a duration pill');

      // Same: dispose container at end of body to cancel the watchdog timer.
      container.dispose();
    });
  });
}

