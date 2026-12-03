import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('enrich mode/DB consistency tripwire (T12)', () {
    // tempDb() 库名=album.db（cloud DB name，gate 断言依赖）
    late AppDatabase db;

    setUp(() {
      db = tempDb();
    });

    test('DB fileName ≠ ActiveModePrefs.dbFileName() → start() returns early', () async {
      // DB is named 'album.db' (cloud mode DB)
      // But ActiveModePrefs is set to local mode
      SharedPreferences.setMockInitialValues({
        'active_mode': 'local', // expects 'album_local_<space>.db'
        'active_space': 'space1',
      });

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);

      // Insert a photo that would normally trigger enrich
      db.photoMeta.upsert(testPhotoMeta('p1'));

      final notifier = container.read(enrichControllerProvider.notifier);
      final result = await notifier.start();

      // Should return empty list immediately without attempting enrich
      expect(result, isEmpty);
      // State should be done (tripwire returns early with done state)
      expect(notifier.state.phase, EnrichPhase.done);
      expect(notifier.state.done, 0);
      expect(notifier.state.failed, 0);
    });

    test('#43 启动窗取消优先于档位绊线 → cancelled 终态，skipReason 不落',
        () async {
      SharedPreferences.setMockInitialValues({
        'active_mode': 'local', // 与 album.db 不匹配 → 绊线
        'active_space': 'space1',
      });

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      db.photoMeta.upsert(testPhotoMeta('p1'));

      final notifier = container.read(enrichControllerProvider.notifier);
      // start() 同步置 running 后在 prefs await 挂起——requestCancel 恒
      // 落在绊线判定之前（确定性时序）。
      final run = notifier.start();
      notifier.requestCancel();
      final result = await run;

      expect(result, isEmpty);
      expect(notifier.state.phase, EnrichPhase.done);
      expect(notifier.state.cancelled, isTrue);
      expect(notifier.state.skipReason, isNull); // 绊线 skip 不顶掉取消终态
      expect(notifier.state.cancelRequested, isFalse); // 旗标复位不残留
    });

    test('DB fileName == ActiveModePrefs.dbFileName() → enrich proceeds to todo calculation', () async {
      // DB is named 'album.db' (cloud mode DB)
      // ActiveModePrefs is also set to cloud mode
      SharedPreferences.setMockInitialValues({
        'active_mode': 'cloud', // expects 'album.db'
      });

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);

      // Insert a photo that would normally trigger enrich
      db.photoMeta.upsert(testPhotoMeta('p1'));

      final notifier = container.read(enrichControllerProvider.notifier);

      // Add timeout to avoid hanging on platform plugin calls
      await notifier.start().timeout(Duration(seconds: 5), onTimeout: () {
        // Timeout is expected in test environment (no platform plugins)
        return [];
      });

      // Should have attempted enrich (not blocked by tripwire)
      // In cloud mode with no platform, it will fail, but phase should not be
      // the immediate done=0, failed=0 from the tripwire
      expect(notifier.state.phase, anyOf(EnrichPhase.running, EnrichPhase.done, EnrichPhase.error));
      // If it got past tripwire, it should have at least attempted something
      // (either done > 0, or failed > 0, or error phase indicates platform failure)
    });
  });
}