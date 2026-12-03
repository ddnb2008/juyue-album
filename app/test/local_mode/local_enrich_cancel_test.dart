import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import 'local_enrich_fixture.dart';

void main() {
  group('Local enrich cancel+gate+progress', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;
    late FakeEggVisionEmbed fakeEmbed;
    late LocalEnrichRunner runner;

    setUp(() {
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

    test('① Gate: charging=false → gated, not running', () async {
      // Gate returns charging=false, wifi=true
      Future<({bool charging, bool wifi})> gateFn() async =>
          (charging: false, wifi: true);

      final session = LocalEnrichSession(
        runner: runner,
        gateFn: gateFn,
      );

      // Try to start local enrich with gate failing
      final result = await session.start(
        photoIds: ['p1', 'p2'],
        imagePaths: ['/fake/1.jpg', '/fake/2.jpg'],
      );

      // Should be gated, not running
      expect(session.state.phase, EnrichPhase.gated);
      expect(result, isEmpty);
    });

    test('①b 启动窗取消优先于门控终态 → done+cancelled 标记（非 gated）',
        () async {
      // #43：门控 await 期间来的取消请求不被 gated 终态顶掉/残留。
      Future<({bool charging, bool wifi})> gateFn() async =>
          (charging: false, wifi: true);

      final session = LocalEnrichSession(
        runner: runner,
        gateFn: gateFn,
      );

      // start() 同步置 running 后才在 gate await 挂起——requestCancel
      // 恒落在门控判定之前（确定性时序）。
      final run = session.start(
        photoIds: ['p1', 'p2'],
        imagePaths: ['/fake/1.jpg', '/fake/2.jpg'],
      );
      session.requestCancel();
      final result = await run;

      expect(result, isEmpty);
      expect(session.state.phase, EnrichPhase.done);
      expect(session.state.cancelled, isTrue); // #31 终态取消标记
      expect(session.state.cancelRequested, isFalse); // 旗标随终态复位
    });

    test('② Cancel: requestCancel() → current photo completes, phase=done',
        () async {
      Future<({bool charging, bool wifi})> gateFn() async =>
          (charging: true, wifi: true);

      final session = LocalEnrichSession(
        runner: runner,
        gateFn: gateFn,
      );

      // Start with 5 photos
      final future = session.start(
        photoIds: ['p1', 'p2', 'p3', 'p4', 'p5'],
        imagePaths: [
          '/fake/1.jpg',
          '/fake/2.jpg',
          '/fake/3.jpg',
          '/fake/4.jpg',
          '/fake/5.jpg',
        ],
      );

      // Wait a bit for first photo to start
      await Future.delayed(const Duration(milliseconds: 50));

      // Request cancel
      session.requestCancel();

      // Wait for completion
      await future;

      // Should be done (not error), cancelRequested reset to false
      expect(session.state.phase, EnrichPhase.done);
      expect(session.state.cancelRequested, false);
      // Should have processed at least 1 photo (current completes)
      expect(session.state.done, greaterThanOrEqualTo(1));
    });

    test('③ Idempotent cancel: double requestCancel() no crash', () {
      final session = LocalEnrichSession(
        runner: runner,
        gateFn: () async => (charging: true, wifi: true),
      );

      // Manually set to running state
      session.state = const EnrichState(phase: EnrichPhase.running);

      // Call cancel twice
      session.requestCancel();
      session.requestCancel();

      // Should not crash, cancelRequested should be true
      expect(session.state.cancelRequested, true);
    });

    test('④ Progress: 10 photos done 1..10', () async {
      Future<({bool charging, bool wifi})> gateFn() async =>
          (charging: true, wifi: true);

      final session = LocalEnrichSession(
        runner: runner,
        gateFn: gateFn,
      );

      final photoIds = List.generate(10, (i) => 'p$i');
      final imagePaths = List.generate(10, (i) => '/fake/$i.jpg');

      await session.start(
        photoIds: photoIds,
        imagePaths: imagePaths,
      );

      // All 10 should be done
      expect(session.state.phase, EnrichPhase.done);
      expect(session.state.done, 10);
      expect(session.state.total, 10);
      expect(session.state.failed, 0);
    });

    test('⑤ Failed collection: 3 throw → failed=3/done=7', () async {
      Future<({bool charging, bool wifi})> gateFn() async =>
          (charging: true, wifi: true);

      // Make embedder fail on photos 2, 5, 8
      fakeEmbed.failOn = {'2', '5', '8'};

      final session = LocalEnrichSession(
        runner: runner,
        gateFn: gateFn,
      );

      final photoIds = List.generate(10, (i) => 'p$i');
      final imagePaths = List.generate(10, (i) => '/fake/$i.jpg');

      await session.start(
        photoIds: photoIds,
        imagePaths: imagePaths,
      );

      // 3 should fail, 7 should succeed
      expect(session.state.phase, EnrichPhase.done);
      expect(session.state.done, 10);
      expect(session.state.failed, 3);
    });
  });
}
