import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';

import 'local_enrich_fixture.dart';

/// Mock embedder with controllable delay and concurrency tracking.
class _MockEmbedder implements EggVisionEmbed {
  _MockEmbedder({this.delayMs = 10});

  final int delayMs;
  var callCount = 0;
  var currentConcurrent = 0;
  var maxConcurrent = 0;

  @override
  String get visionModelPath => '/mock/vision';
  @override
  String get textModelPath => '/mock/text';

  @override
  Future<Float32List> embed(String imagePath) async {
    callCount++;
    currentConcurrent++;
    if (currentConcurrent > maxConcurrent) {
      maxConcurrent = currentConcurrent;
    }
    await Future.delayed(Duration(milliseconds: delayMs));
    currentConcurrent--;
    return Float32List(768);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Local enrich concurrency gate', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;

    setUp(() {
      fx = localEnrichFixture();
      photoTagDao = fx.photoTagDao;
      visualVecStore = fx.visualVecStore;
    });

    test('10 photos with concurrency=2 → max 2 simultaneous', () async {
      final embedder = _MockEmbedder(delayMs: 50);
      final runner = LocalEnrichRunner(
        embedder: embedder,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
      );

      final session = LocalEnrichSession(runner: runner);

      // 10 photos.
      final photoIds = List.generate(10, (i) => 'p$i');
      final imagePaths = List.generate(10, (i) => '/path/p$i.jpg');

      await session.start(photoIds: photoIds, imagePaths: imagePaths);

      // Concurrency should be capped at kLocalEnrichConcurrency (2).
      expect(embedder.maxConcurrent, lessThanOrEqualTo(kLocalEnrichConcurrency));
      expect(embedder.callCount, 10);

      // All photos processed.
      final tagCount = fx.db.select('SELECT COUNT(*) c FROM photo_tag').first['c'] as int;
      final vecCount = fx.db.select('SELECT COUNT(*) c FROM visual_vec').first['c'] as int;
      expect(tagCount, 10);
      expect(vecCount, 10);
    });

  });

  group('Thermal throttle', () {
    test('WARM thermal status → concurrency halved (min 1)', () {
      ThermalMonitor.instance.debugSetStatus(ThermalStatus.warm);
      final limit = ThermalMonitor.instance.concurrencyLimit(kLocalEnrichConcurrency);
      // 减半向上取整语义：3→2（与 2→1 同式，断言写派生值防调参破门禁）。
      expect(limit, (kLocalEnrichConcurrency + 1) ~/ 2);

      ThermalMonitor.instance.debugSetStatus(ThermalStatus.normal);
      final restored = ThermalMonitor.instance.concurrencyLimit(kLocalEnrichConcurrency);
      expect(restored, kLocalEnrichConcurrency);

      ThermalMonitor.instance.debugClear();
    });

    test('thermal status NORMAL → full concurrency', () {
      ThermalMonitor.instance.debugSetStatus(ThermalStatus.normal);
      final limit = ThermalMonitor.instance.concurrencyLimit(kLocalEnrichConcurrency);
      expect(limit, kLocalEnrichConcurrency);
      ThermalMonitor.instance.debugClear();
    });
  });

  group('Segment timing logs', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;

    setUp(() {
      fx = localEnrichFixture();
      photoTagDao = fx.photoTagDao;
      visualVecStore = fx.visualVecStore;
    });

    test('enrichOne logs 5-segment timing', () async {
      final embedder = _MockEmbedder(delayMs: 5);
      final runner = LocalEnrichRunner(
        embedder: embedder,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
      );

      // Capture debugPrint output.
      final logs = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null && message.contains('[local-enrich]')) {
          logs.add(message);
        }
      };

      await runner.enrichOne(photoId: 'p1', imagePath: '/path/p1.jpg');

      debugPrint = originalPrint;

      // Should log timing line with 5 segments.
      final timingLog = logs.firstWhere(
        (l) => l.contains('preproc_ms=') && l.contains('vision_ms='),
        orElse: () => '',
      );
      expect(timingLog, isNotEmpty);
      expect(timingLog, contains('photo=p1'));
      expect(timingLog, contains('preproc_ms='));
      expect(timingLog, contains('vision_ms='));
      expect(timingLog, contains('decode_ms='));
      expect(timingLog, contains('embed_ms='));
      expect(timingLog, contains('total_ms='));
      expect(timingLog, contains('lanes=ok'));
    });
  });
}
