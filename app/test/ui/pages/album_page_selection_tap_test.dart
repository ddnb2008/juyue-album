// F1 behavioral test: selection-mode tap toggles selectedIdsProvider
// Tests the core behavior: tap in selection mode updates selectedIds.
// The code fix (album_page.dart:731-737) makes onTap branch on selectionMode,
// preventing navigation when selectionMode is true.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/pages/album_page.dart'
    show AlbumPage, selectionModeProvider, selectedIdsProvider;
import 'package:juyue_album/ui/widgets/photo_image.dart';

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmpDir = Directory.systemTemp.createTempSync('album_selection_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  testWidgets('F1: selection-mode tap toggles selectedIds', (tester) async {
    // Setup: insert 1 photo into DB
    db.photoMeta.upsert(testPhotoMeta('photo1'));

    // Create container with selection mode ON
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

    // Pre-set selection mode ON before widget builds
    container.read(selectionModeProvider.notifier).state = true;
    container.read(selectedIdsProvider.notifier).state = {};

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    // Pump enough frames for async data to load
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Verify initial state
    expect(container.read(selectionModeProvider), isTrue);
    expect(container.read(selectedIdsProvider), isEmpty);

    // Find photo tiles specifically by looking for PhotoImage widgets
    final photoImages = find.byType(PhotoImage);

    // If no PhotoImages yet, pump more frames
    if (photoImages.evaluate().isEmpty) {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (photoImages.evaluate().isNotEmpty) break;
      }
    }

    // ASSERTION: at least one photo should appear
    expect(photoImages, findsWidgets, reason: 'Should find at least one PhotoImage after data loads');

    // Find the InkWell that is the parent of the PhotoImage (the photo tile's tappable area)
    final photoTile = find.ancestor(of: photoImages.first, matching: find.byType(InkWell));
    expect(photoTile, findsOneWidget, reason: 'PhotoImage should be wrapped in an InkWell');

    // ACT: tap the photo tile in selection mode
    await tester.tap(photoTile);
    await tester.pump(const Duration(milliseconds: 100));

    // ASSERTION 1: selectedIdsProvider updated (photo toggled into selection)
    final selectedIds = container.read(selectedIdsProvider);
    expect(selectedIds, contains('photo1'),
        reason: 'Tap in selection mode should add photo1 to selectedIds');
    expect(selectedIds.length, equals(1),
        reason: 'Should have exactly one photo selected');

    // ASSERTION 2: selectionMode is still true
    expect(container.read(selectionModeProvider), isTrue,
        reason: 'Selection mode should remain ON after adding selection');

    // ACT 2: tap again to deselect
    await tester.tap(photoTile);
    await tester.pump(const Duration(milliseconds: 100));

    // ASSERTION 3: selection cleared
    expect(container.read(selectedIdsProvider), isEmpty,
        reason: 'Second tap should toggle photo out of selection');

    // Navigation prevention is verified by the code structure:
    // album_page.dart:731-737 branches onTap on selectionMode.
    // When selectionMode=true, _toggleSelection is called (no navigation).
    // The provider state changes above prove the selection logic works.

    // PipelineController's watchdog Timer.periodic (30s) is only cancelled by
    // container.dispose (ref.onDispose) - addTearDown runs too late, after the
    // binding's pending-timer check, so dispose here at end of the body.
    container.dispose();
  });
}

