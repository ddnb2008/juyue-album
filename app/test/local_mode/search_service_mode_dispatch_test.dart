import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_retrieval.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../agent/tool_query_test_helpers.dart' as h;

/// Mock text embed function (returns 768-dim L2-normalized vector)
Future<Float32List> _mockTextEmbed(String text) async {
  final vec = Float32List(768);
  for (var i = 0; i < 768; i++) {
    vec[i] = 0.001; // uniform small values
  }
  // L2 normalize
  var norm = 0.0;
  for (final v in vec) {
    norm += v * v;
  }
  norm = math.sqrt(norm);
  for (var i = 0; i < 768; i++) {
    vec[i] /= norm;
  }
  return vec;
}

/// Create a real-migration database for testing（temp 目录自清理）。
AppDatabase _createTestDb() {
  final tmp = Directory.systemTemp.createTempSync('search_dispatch_test_db');
  final db = AppDatabase.openAt(
      File('${tmp.path}${Platform.pathSeparator}album.db'));
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late AppDatabase db;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('search_dispatch_test');
    final dbFile = File('${tempDir.path}/test.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() async {
    db.close();
    await tempDir.delete(recursive: true);
  });

  group('SearchService mode dispatch', () {
    test('local mode → LocalRetrievalRunner called, mode="local"', () async {
      // Set mode to local
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      var runnerCallCount = 0;

      // Create a real LocalRetrievalRunner with mock dependencies
      final testDb = _createTestDb();
      final visualVec = testDb.visualVec;
      final ocrVec = testDb.ocrFullVec;

      final service = SearchService(
        db: db,
        embedder: _MockEmbedder(),
        localRunnerFactory: () async {
          runnerCallCount++;
          return LocalRetrievalRunner(
            textEmbed: _mockTextEmbed,
            visualVec: visualVec,
            ocrVec: ocrVec,
          );
        },
      );

      final result = await service.search('test query');

      expect(runnerCallCount, 1, reason: 'LocalRetrievalRunner should be built once');
      expect(result.mode, 'local', reason: 'Result mode should be "local"');
      expect(result.verdict, isIn(['ok', 'no_result']));

    });

    test('mode switch local→cloud→local → runner rebuilt each time', () async {
      var runnerBuildCount = 0;

      final testDb = _createTestDb();
      final visualVec = testDb.visualVec;
      final ocrVec = testDb.ocrFullVec;

      final service = SearchService(
        db: db,
        embedder: _MockEmbedder(),
        localRunnerFactory: () async {
          runnerBuildCount++;
          return LocalRetrievalRunner(
            textEmbed: _mockTextEmbed,
            visualVec: visualVec,
            ocrVec: ocrVec,
          );
        },
      );

      // 1) local mode → build runner
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      await service.search('query1');
      expect(runnerBuildCount, 1);

      // 2) switch to cloud → runner should be cleared
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      try {
        await service.search('query2');
      } catch (_) {
        // V21 may fail, OK
      }
      expect(runnerBuildCount, 1, reason: 'Cloud mode should not rebuild runner');

      // 3) switch back to local → runner should be rebuilt (cache invalidation)
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      await service.search('query3');
      expect(runnerBuildCount, 2,
          reason: 'Mode switch local→cloud→local should rebuild runner');

    });
  });

  group('P8 本地档出口收口', () {
    PhotoMeta dated(String id, DateTime t) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: t,
        );

    SearchService serviceWith(List<String> ids) => SearchService(
          db: db,
          embedder: _MockEmbedder(),
          localRunnerFactory: () async => _FixedRunner(ids, _createTestDb()),
        );

    test('本地档结果不含软删照片', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      db.photoMeta.upsert(h.makePhoto('live1'));
      db.photoMeta.upsert(h.makePhoto('gone1', deleted: true));
      final r = await serviceWith(['live1', 'gone1']).search('test query');
      expect(r.mode, 'local');
      expect([for (final it in r.items) it.photoId], ['live1']);
      expect(r.verdict, 'ok');
    });

    test('本地档按时间窗收口并计 windowDropped', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      db.photoMeta.upsert(dated('in', DateTime(2026, 10, 10)));
      db.photoMeta.upsert(dated('out', DateTime(2026, 9, 10)));
      final r = await serviceWith(['in', 'out']).search('2026年10月的照片');
      expect([for (final it in r.items) it.photoId], ['in']);
      expect(r.windowDropped, 1);
      expect(r.verdict, 'ok');
    });

    test('本地档全部被滤掉时 verdict=no_result', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      db.photoMeta.upsert(dated('out', DateTime(2026, 9, 10)));
      // ghost：向量池残留的已删/不存在 id
      final r = await serviceWith(['out', 'ghost']).search('2026年10月的照片');
      expect(r.items, isEmpty);
      expect(r.verdict, 'no_result');
      expect(r.windowDropped, 1);
      expect(r.mode, 'local');
    });
  });
}

/// Mock EmbeddingClient for testing
class _MockEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async {
    return _mockTextEmbed(text);
  }

  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async {
    return [for (final t in texts) await embedText(t)];
  }

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async {
    return [];
  }

  @override
  Future<Float32List> embedOne(File thumb) async {
    return _mockTextEmbed('mock');
  }
}

/// P8：假本地 runner——固定回 [ids]（不走向量），用于验证出口收口。
class _FixedRunner extends LocalRetrievalRunner {
  _FixedRunner(this.ids, AppDatabase testDb)
      : super(
            textEmbed: _mockTextEmbed,
            visualVec: testDb.visualVec,
            ocrVec: testDb.ocrFullVec);
  final List<String> ids;

  @override
  Future<SearchResult> run(String query) async => SearchResult(
        query: query,
        verdict: ids.isEmpty ? 'no_result' : 'ok',
        items: [
          for (final id in ids)
            SearchItem(photoId: id, score: .9, source: 'local_fused'),
        ],
        imagesSent: 0,
        cacheHits: 0,
        tier: 'vector_only',
        degraded: false,
        mode: 'local',
      );
}
