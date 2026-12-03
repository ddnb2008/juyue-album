/// v21 提速批回归（2026-11-14 S1）：
/// ① 双 query 嵌入先于判官打分在途（两段串行 RTT 并一段）；
/// ② query 向量 LRU——重复搜索不再重复嵌入（#399 同款键=模型名|query），
///    缓存命中路径与未命中同结果（同向量同命中）；
/// ③ 嵌入失败仍如实上抛（ignore() 只压未处理错误噪声，不吞链上异常）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/embedding/text_emb_v3.dart';
import 'package:juyue_album/data/embedding/tongyi_embedding.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/retrieval_v21.dart';

class _EmbedFailure implements Exception {}

/// 视觉通道假嵌入（tongyi）：计数+记录入参，可挂起（并行性测试）。
class _CountingTongyi implements TongyiEmbeddingClient {
  _CountingTongyi({this.gate, this.boom = false});

  final Completer<void>? gate;
  final bool boom;
  int calls = 0;
  final texts = <String>[];

  @override
  Future<Float32List> embedText(String text) async {
    calls++;
    texts.add(text);
    if (boom) throw _EmbedFailure();
    if (gate != null) await gate!.future;
    return _axis(0); // e0 方向
  }

  Float32List _axis(int k) {
    final v = Float32List(AppConfig.embeddingDim);
    v[k] = 1.0;
    return v;
  }

  @override
  Future<Float32List> embedOne(File thumb) async =>
      throw UnimplementedError('embedOne(File) not needed in test');

  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      throw UnimplementedError('embedTextBatch not needed in test');

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async => throw UnimplementedError('embedAll not needed in test');

  @override
  void dispose() {}
}

/// 文本通道假嵌入（TextEmbV3）：计数+记录入参，可挂起。
class _CountingTextEmb implements TextEmbV3Client {
  _CountingTextEmb({this.gate});

  final Completer<void>? gate;
  int calls = 0;
  final texts = <String>[];

  @override
  final String apiKey = 'test';

  @override
  Future<Float32List> embedOne(String text) async {
    calls++;
    texts.add(text);
    if (gate != null) await gate!.future;
    // 真实维度：qwen3.7-text-embedding=1024（ocr_full_vec 预期维）。
    final v = Float32List(1024);
    v[1] = 1.0; // e1 方向
    return v;
  }

  @override
  Future<List<Float32List>> embedBatch(List<String> texts) async =>
      throw UnimplementedError('embedBatch not needed in test');
}

/// 脚本化判官：judgeIntentScore 可挂起并返回定值；判定面全 yes。
class _ScriptedJudge implements NoResultJudge {
  _ScriptedJudge({this.gate});

  final Completer<void>? gate;
  int started = 0;

  @override
  Future<(int, bool)> judgeIntentScore(String query) async {
    started++;
    if (gate != null) await gate!.future;
    return (50, false); // 中性意图分
  }

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirm({
    required String query,
    required List<String> imagesBase64,
    bool strict = false,
  }) async => JudgeVerdict(
      answer: 'yes', hitIndexes: List.generate(imagesBase64.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmSlim({
    required String query,
    required List<String> imagesBase64,
  }) async => throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirmByPids({
    required String query,
    required List<String> pids,
    required Map<String, String> pidToImage,
    required Map<String, String> ocrTexts,
    bool strict = false,
  }) async => throw UnimplementedError('confirmByPids not needed in test');

  @override
  Future<JudgeVerdict> confirmText({
    required String query,
    required List<(String, String?)> items,
  }) async => const JudgeVerdict(answer: 'yes', hitIndexes: [1]);

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<bool> strictRecheck({
    required String query,
    required String imageBase64,
  }) async => true;
}

void main() {
  late AppDatabase db;
  late File tmp;
  late Directory thumbDir;

  setUp(() {
    tmp = File(
        '${Directory.systemTemp.path}/v21pc_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
    thumbDir = Directory.systemTemp.createTempSync('thumbs_v21pc');
  });

  tearDown(() {
    db.close();
    if (tmp.existsSync()) tmp.deleteSync();
    thumbDir.deleteSync(recursive: true);
  });

  Float32List axis(int k) {
    final v = Float32List(AppConfig.embeddingDim);
    v[k] = 1.0;
    return v;
  }

  /// 文本空间语料向量（ocr_full_vec 预期 1024 维）。
  Float32List textAxis() {
    final v = Float32List(1024);
    v[1] = 1.0;
    return v;
  }

  /// 语料：p1 视觉向量=e0、文本向量=e1，带缩略图与 OCR 文本
  /// （判定面全 yes → 双通道各命中 p1）。
  void seedP1() {
    final f = File('${thumbDir.path}/p1.jpg');
    f.writeAsBytesSync(List.filled(8, 7));
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: '/x/p1.jpg',
      sha256: 'sha_p1',
      thumbPath: f.path,
      timeSource: TimeSource.none,
      modality: MediaModality.photo,
      createdAt: DateTime.now(),
    ));
    db.visualVec.upsert('p1', axis(0));
    db.ocrFullVec.upsert('p1', textAxis());
    db.ocrMeta.upsert(const OcrRow(
      photoId: 'p1',
      text: '猫在窗台上',
      density: 0.1,
      nBlocks: 1,
      status: 'done',
      source: 'test',
    ));
  }

  test('双 query 嵌入在判官打分返回前已在途（两段 RTT 并一段）', () async {
    final judgeGate = Completer<void>();
    final embGate = Completer<void>();
    final tongyi = _CountingTongyi(gate: embGate);
    final text = _CountingTextEmb(gate: embGate);
    final judge = _ScriptedJudge(gate: judgeGate);
    final runner = V21Runner(
      db: db,
      tongyi: tongyi,
      textEmb: text,
      intentJudge: judge,
      mainJudge: judge,
    );

    final done = runner.run('猫');
    await Future<void>.delayed(Duration.zero);
    expect(judge.started, 1, reason: '判官打分应已进入 await');
    expect(tongyi.calls, 1, reason: '判官未返回前视觉嵌入必须已在途（旧实现此处=0）');
    expect(text.calls, 1, reason: '判官未返回前文本嵌入必须已在途（旧实现此处=0）');

    embGate.complete();
    judgeGate.complete();
    final r = await done;
    expect(r.verdict, 'no_result'); // 空库：双池为空，不触达判定链
    expect(r.mode, 'v21');
  });

  test('重复搜索走 LRU：双通道各只嵌一次，命中与未命中同结果（同向量）', () async {
    seedP1();
    final tongyi = _CountingTongyi();
    final text = _CountingTextEmb();
    final judge = _ScriptedJudge();
    final runner = V21Runner(
      db: db,
      tongyi: tongyi,
      textEmb: text,
      intentJudge: judge,
      mainJudge: judge,
    );

    final r1 = await runner.run('猫');
    expect(tongyi.calls, 1);
    expect(text.calls, 1);
    expect(tongyi.texts.single, '猫？', reason: '视觉通道词+？（U+FF1F）口径锁死');
    expect(text.texts.single, '猫');
    expect(r1.items.map((i) => i.photoId), ['p1']);
    expect(r1.verdict, 'ok');

    final r2 = await runner.run('猫');
    expect(tongyi.calls, 1, reason: '重复搜索视觉通道不得重复嵌入');
    expect(text.calls, 1, reason: '重复搜索文本通道不得重复嵌入');
    // 同向量 → 同 cos → 同命中同分（若缓存串味/丢向量，此断言翻红）。
    expect(r2.items.map((i) => i.photoId), r1.items.map((i) => i.photoId));
    expect(r2.items.single.score, r1.items.single.score);
    expect(r2.verdict, r1.verdict);

    final r3 = await runner.run('狗');
    expect(tongyi.calls, 2, reason: '不同 query 必须重新嵌入（键不串）');
    expect(text.calls, 2);
    expect(r3.items.single.photoId, 'p1'); // 假嵌入返回同向量 → 同命中
  });

  test('嵌入失败如实上抛（并行启动与缓存不吞异常）', () async {
    final runner = V21Runner(
      db: db,
      tongyi: _CountingTongyi(boom: true),
      textEmb: _CountingTextEmb(),
      intentJudge: _ScriptedJudge(),
      mainJudge: _ScriptedJudge(),
    );
    await expectLater(runner.run('猫'), throwsA(isA<_EmbedFailure>()));
  });
}
