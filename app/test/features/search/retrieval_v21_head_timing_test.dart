/// P6-TIMING：v21 检索头部三段耗时日志（仅调试包；改写器已删，唯一路径）。
/// 只断言前缀与三个整数字段；日志不含 query、照片 id、OCR 内容。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/embedding/text_emb_v3.dart';
import 'package:juyue_album/data/embedding/tongyi_embedding.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/features/search/retrieval_v21.dart';

class _Emb implements TongyiEmbeddingClient {
  Float32List _axis() {
    final v = Float32List(AppConfig.embeddingDim);
    v[0] = 1.0;
    return v;
  }

  @override
  Future<Float32List> embedText(String text) async => _axis();

  @override
  Future<Float32List> embedOne(File thumb) async => _axis();

  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      [for (final _ in texts) _axis()];

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async => const [];

  @override
  void dispose() {}
}

class _TextEmb implements TextEmbV3Client {
  @override
  final String apiKey = 'test';

  @override
  Future<Float32List> embedOne(String text) async {
    final v = Float32List(1024);
    v[1] = 1.0;
    return v;
  }

  @override
  Future<List<Float32List>> embedBatch(List<String> texts) async =>
      [for (final t in texts) await embedOne(t)];
}

class _Judge implements NoResultJudge {
  @override
  Future<(int, bool)> judgeIntentScore(String query) async => (50, false);

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirm({required String query,
    required List<String> imagesBase64, bool strict = false}) async =>
      const JudgeVerdict(answer: 'yes');

  @override
  Future<JudgeVerdict> confirmSlim({required String query,
    required List<String> imagesBase64}) async =>
      const JudgeVerdict(answer: 'yes');

  @override
  Future<JudgeVerdict> confirmByPids({required String query,
    required List<String> pids, required Map<String, String> pidToImage,
    required Map<String, String> ocrTexts, bool strict = false}) async =>
      const JudgeVerdict(answer: 'yes');

  @override
  Future<JudgeVerdict> confirmText({required String query,
    required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'yes');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<bool> strictRecheck({required String query,
    required String imageBase64}) async => true;
}

void main() {
  final logs = <String>[];
  DebugPrintCallback? original;
  late AppDatabase db;
  late File tmp;

  setUp(() {
    logs.clear();
    original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    tmp = File(
        '${Directory.systemTemp.path}/v21head_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
  });
  tearDown(() {
    if (original != null) debugPrint = original!;
    db.close();
    if (tmp.existsSync()) tmp.deleteSync();
  });

  test('检索头部打印 [album-v21] head ms intent/embed/load 三段整数', () async {
    final runner = V21Runner(
      db: db,
      tongyi: _Emb(),
      textEmb: _TextEmb(),
      intentJudge: _Judge(),
      mainJudge: _Judge(),
    );

    await runner.run('synthetic-task');

    final lines = logs.where((l) => l.startsWith('[album-v21] head ms ')).toList();
    expect(lines, hasLength(1));
    final m = RegExp(
            r'^\[album-v21\] head ms intent=(\d+) embed=(\d+) load=(\d+)$')
        .firstMatch(lines.single);
    expect(m, isNotNull, reason: '格式=[album-v21] head ms intent/i embed=i load=i');
    for (final g in [1, 2, 3]) {
      expect(int.parse(m!.group(g)!), greaterThanOrEqualTo(0));
    }
    expect(lines.single, isNot(contains('synthetic-task')));
  });
}
