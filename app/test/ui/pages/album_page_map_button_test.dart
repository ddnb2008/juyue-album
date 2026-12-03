// D6 fix verification: map button exists in the AppBar
// The AppBar should contain
// a map IconButton with tooltip '地图' that navigates to '/map'.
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
import 'package:juyue_album/ui/pages/album_page.dart' show AlbumPage;

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmpDir = Directory.systemTemp.createTempSync('album_map_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  testWidgets('D6: AppBar contains map button', (tester) async {
    // Setup: insert 1 photo into DB
    db.photoMeta.upsert(testPhotoMeta('photo1'));

    // Create container with default groupBy (events)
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

    // Pump enough frames for async data to load
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // ASSERTION: map button with tooltip '地图' exists in AppBar
    final mapButton = find.byTooltip('地图');
    expect(mapButton, findsOneWidget,
        reason: 'AppBar should contain map button with tooltip 地图');

    // Verify the icon is Icons.map_outlined
    final iconFinder = find.descendant(of: mapButton, matching: find.byIcon(Icons.map_outlined));
    expect(iconFinder, findsOneWidget,
        reason: 'Map button should use Icons.map_outlined');

    // PipelineController's watchdog Timer.periodic (30s) is only cancelled by
    // container.dispose (ref.onDispose) - addTearDown runs too late, after the
    // binding's pending-timer check, so dispose here at end of the body.
    container.dispose();
  });
}

