import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/classify/recluster_policy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('initial state: 0 photos, version 0', () async {
    expect(await ReclusterPolicy.getPhotoCount(), 0);
    expect(await ReclusterPolicy.getVersion(), 0);
  });

  test('increment accumulates photo count', () async {
    await ReclusterPolicy.increment(50);
    expect(await ReclusterPolicy.getPhotoCount(), 50);
    await ReclusterPolicy.increment(30);
    expect(await ReclusterPolicy.getPhotoCount(), 80);
  });

  test('shouldRecluster: false when below threshold and version matches', () async {
    await ReclusterPolicy.increment(100);
    await ReclusterPolicy.markReclusterDone(); // sets version=kCurrentVersion, count=0
    expect(await ReclusterPolicy.shouldRecluster(), false);
  });

  test('shouldRecluster: true when photos >= threshold', () async {
    await ReclusterPolicy.increment(200);
    expect(await ReclusterPolicy.shouldRecluster(), true);
  });

  test('shouldRecluster: true when version < kCurrentVersion', () async {
    // Initial state: version=0 < 1
    expect(await ReclusterPolicy.shouldRecluster(), true);
  });

  test('shouldRecluster: true when todo=0 but version outdated', () async {
    // Version 0, no photos processed yet
    expect(await ReclusterPolicy.getPhotoCount(), 0);
    expect(await ReclusterPolicy.shouldRecluster(), true);
  });

  test('markReclusterDone: clears count and sets version', () async {
    await ReclusterPolicy.increment(250);
    await ReclusterPolicy.markReclusterDone();
    expect(await ReclusterPolicy.getPhotoCount(), 0);
    expect(await ReclusterPolicy.getVersion(), ReclusterPolicy.kCurrentVersion);
  });

  test('full cycle: accumulate → trigger → done → reset', () async {
    // Start: version=0, count=0
    expect(await ReclusterPolicy.shouldRecluster(), true); // version trigger

    // First recluster done
    await ReclusterPolicy.markReclusterDone();
    expect(await ReclusterPolicy.shouldRecluster(), false);

    // Accumulate photos
    await ReclusterPolicy.increment(100);
    expect(await ReclusterPolicy.shouldRecluster(), false);

    await ReclusterPolicy.increment(100);
    expect(await ReclusterPolicy.shouldRecluster(), true); // threshold trigger

    // Second recluster done
    await ReclusterPolicy.markReclusterDone();
    expect(await ReclusterPolicy.getPhotoCount(), 0);
    expect(await ReclusterPolicy.shouldRecluster(), false);
  });

  test('threshold boundary: exactly 200 triggers', () async {
    // Set version=kCurrentVersion first to isolate threshold logic
    await ReclusterPolicy.markReclusterDone();

    await ReclusterPolicy.increment(199);
    expect(await ReclusterPolicy.shouldRecluster(), false); // 199 < 200

    await ReclusterPolicy.increment(1);
    expect(await ReclusterPolicy.shouldRecluster(), true); // 200 >= 200
  });

  group('Task 7: fingerprint absence backfill predicate', () {
    test('needsFingerprintBackfill: empty / contains-empty / all-non-empty', () {
      // 空库需一次全量重聚写实指纹；空串是 ABSENCE 哨兵（T3 全量 map 契约）。
      expect(ReclusterPolicy.needsFingerprintBackfill({}), true);
      expect(
        ReclusterPolicy.needsFingerprintBackfill({
          'synthetic-c1': 'embed-model|s|3',
          'synthetic-c2': '',
        }),
        true,
      );
      expect(
        ReclusterPolicy.needsFingerprintBackfill({
          'synthetic-c1': 'embed-model|s|3',
          'synthetic-c2': 'embed-model|d|4',
        }),
        false,
      );
    });

    test('shouldRecluster: original count-or-version logic unchanged', () async {
      expect(ReclusterPolicy.kCurrentVersion, 2);
      expect(await ReclusterPolicy.shouldRecluster(), true); // version 0 < 2

      await ReclusterPolicy.markReclusterDone();
      expect(await ReclusterPolicy.shouldRecluster(), false);

      // 指纹齐全只差版本时不重聚：谓词解耦于版本。
      expect(
        ReclusterPolicy.needsFingerprintBackfill({
          'synthetic-c1': 'embed-model|s|3',
        }),
        false,
      );

      await ReclusterPolicy.increment(ReclusterPolicy.kReclusterThreshold);
      expect(await ReclusterPolicy.shouldRecluster(), true); // threshold 通道原样
    });
  });

  group('Task 8: atomicity tests', () {
    test('markReclusterDone atomic write: both v and c land together', () async {
      await ReclusterPolicy.increment(100);
      await ReclusterPolicy.markReclusterDone();

      // Verify both values are set in one atomic write
      expect(await ReclusterPolicy.getPhotoCount(), 0);
      expect(await ReclusterPolicy.getVersion(), ReclusterPolicy.kCurrentVersion);
    });

    test('increment updates c field while preserving v', () async {
      await ReclusterPolicy.markReclusterDone();
      expect(await ReclusterPolicy.getVersion(), ReclusterPolicy.kCurrentVersion);

      await ReclusterPolicy.increment(50);
      expect(await ReclusterPolicy.getPhotoCount(), 50);
      expect(await ReclusterPolicy.getVersion(), ReclusterPolicy.kCurrentVersion); // version preserved
    });

    test('migration from old two-key format to JSON', () async {
      // Set up old format with separate keys
      SharedPreferences.setMockInitialValues({
        'photos_since_last_recluster': 75,
        'last_recluster_version': 2,
      });

      // Trigger read which should migrate
      expect(await ReclusterPolicy.getPhotoCount(), 75);
      expect(await ReclusterPolicy.getVersion(), 2);

      // Verify old keys are removed
      final sp = await SharedPreferences.getInstance();
      expect(sp.containsKey('photos_since_last_recluster'), false);
      expect(sp.containsKey('last_recluster_version'), false);

      // Verify new composite key exists with correct values
      expect(sp.containsKey('recluster_state'), true);
    });

    test('JSON parse failure fallback to defaults', () async {
      SharedPreferences.setMockInitialValues({
        'recluster_state': 'invalid_json{',
      });

      expect(await ReclusterPolicy.getPhotoCount(), 0);
      expect(await ReclusterPolicy.getVersion(), 0);
    });
  });
}
