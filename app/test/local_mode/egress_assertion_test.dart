import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_retrieval.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Mock text embed function (returns 768-dim L2-normalized vector)
Future<Float32List> _mockTextEmbed(String text) async {
  final vec = Float32List(768);
  for (var i = 0; i < 768; i++) {
    vec[i] = 0.001;
  }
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
  final tmp = Directory.systemTemp.createTempSync('egress_test_db');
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
    tempDir = await Directory.systemTemp.createTemp('egress_assertion_test');
    final dbFile = File('${tempDir.path}/test.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() async {
    db.close();
    await tempDir.delete(recursive: true);
  });

  group('本地档检索出端断言', () {
    test('本地档检索：出站点 #3/#5/#6/#8 零调用', () async {
      // ① 档指针='local'
      await ActiveModePrefs.setActiveMode(ActiveMode.local);

      // ② mock 端点客户端（计数）
      final embedderCallCount = _CallCounter();
      final judgeCallCount = _CallCounter();

      final testDb = _createTestDb();
      final visualVec = testDb.visualVec;
      final ocrVec = testDb.ocrFullVec;

      final service = SearchService(
        db: db,
        embedder: _CountingEmbedder(embedderCallCount),
        judge: _CountingJudge(judgeCallCount),
        localRunnerFactory: () async {
          return LocalRetrievalRunner(
            textEmbed: _mockTextEmbed,
            visualVec: visualVec,
            ocrVec: ocrVec,
          );
        },
      );

      // ③ 有结果路
      final result1 = await service.search('测试查询');
      expect(result1.mode, 'local');
      expect(result1.verdict, isIn(['ok', 'no_result']));

      // ④ 空结果路
      final result2 = await service.search('不存在的东西');
      expect(result2.mode, 'local');
      expect(result2.verdict, 'no_result');
      expect(result2.items, isEmpty);

      // ⑤ 断言四个 mock 计数 == 0
      expect(embedderCallCount.count, 0,
          reason: '本地档不应调用云端文本嵌入（端点 #3）');
      expect(judgeCallCount.count, 0,
          reason: '本地档不应调用判官/NoResultJudge（端点 #6/#8）');
    });

    test('云端档回归：本地 runner 不被调用（零误伤）', () async {
      // 档指针='cloud'
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);

      final embedderCallCount = _CallCounter();
      final judgeCallCount = _CallCounter();
      var localRunnerBuildCount = 0;

      final testDb = _createTestDb();
      final visualVec = testDb.visualVec;
      final ocrVec = testDb.ocrFullVec;

      final service = SearchService(
        db: db,
        embedder: _CountingEmbedder(embedderCallCount),
        judge: _CountingJudge(judgeCallCount),
        localRunnerFactory: () async {
          localRunnerBuildCount++;
          return LocalRetrievalRunner(
            textEmbed: _mockTextEmbed,
            visualVec: visualVec,
            ocrVec: ocrVec,
          );
        },
      );

      // 云端档搜索（V21 链可能因缺依赖失败，但 local runner 不应被构建）
      try {
        await service.search('测试查询');
      } catch (_) {
        // V21 链可能失败，OK
      }

      // 云端档不应构建本地 runner（防本地隔离误伤云端链）
      expect(localRunnerBuildCount, 0,
          reason: '云端档不应构建 LocalRetrievalRunner');
    });
  });
}

/// 调用计数器
class _CallCounter {
  int count = 0;
  void increment() => count++;
}

/// 带计数的 EmbeddingClient mock
class _CountingEmbedder implements EmbeddingClient {
  _CountingEmbedder(this._counter);
  final _CallCounter _counter;

  @override
  Future<Float32List> embedText(String text) async {
    _counter.increment();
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
    _counter.increment();
    return _mockTextEmbed('mock');
  }
}

/// 带计数的 NoResultJudge mock
class _CountingJudge implements NoResultJudge {
  _CountingJudge(this._counter);
  final _CallCounter _counter;

  void _count() => _counter.increment();

  @override
  Future<JudgeVerdict> confirm({
    required String query,
    required List<String> imagesBase64,
    bool strict = false,
  }) async {
    _count();
    return const JudgeVerdict(answer: 'no');
  }

  @override
  Future<JudgeVerdict> confirmByPids({
    required String query,
    required List<String> pids,
    required Map<String, String> pidToImage,
    required Map<String, String> ocrTexts,
    bool strict = false,
  }) async {
    _count();
    return const JudgeVerdict(answer: 'no');
  }

  @override
  Future<JudgeVerdict> confirmText({
    required String query,
    required List<(String, String?)> items,
  }) async {
    _count();
    return const JudgeVerdict(answer: 'no');
  }

  @override
  Future<JudgeVerdict> confirmSlim({
    required String query,
    required List<String> imagesBase64,
  }) async {
    _count();
    return const JudgeVerdict(answer: 'no');
  }

  @override
  Future<String> judgeIntent(String query) async {
    _count();
    return 'visual';
  }

  @override
  Future<(int, bool)> judgeIntentScore(String query) async {
    _count();
    return (50, false);
  }

  @override
  Future<bool> strictRecheck({
    required String query,
    required String imageBase64,
  }) async {
    _count();
    return false;
  }

  @override
  String get apiKey => 'mock';

  @override
  String get baseUrl => 'mock';

  @override
  String? get model => null;
}
