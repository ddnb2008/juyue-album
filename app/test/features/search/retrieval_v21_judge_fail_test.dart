/// v21 判官故障诚实化回归（2026-11-14 S3）：
/// answer==null=判官调用失败（网络等）≠真否决（answer=='no'）。v3 先例
/// （search_service 首批全失败 fail-open，N7/F8）：失败时保留未验证候选，
/// 结果标 degraded=true/cause='judge_fail'；真否决照旧过滤。
/// p1=仅文本候选（无视觉向量，只能走 confirmText 判定点），p2=仅视觉候选
/// （无文本向量无 OCR，只能走窗判 confirm 判定点）——两候选通道互斥，各自
/// 独立锁一个判定点：任一判定点单独回归（丢弃 answer==null 候选）都会令
/// 对应断言失败，不存在被另一判定点救活的假绿。
library;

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

class _CountingTongyi implements TongyiEmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async => _axis(0);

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

class _CountingTextEmb implements TextEmbV3Client {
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
      throw UnimplementedError('embedBatch not needed in test');
}

/// 判官脚本：judgeFace 全按 [verdict] 定值返回（answer==null=调用失败）。
class _ConstJudge implements NoResultJudge {
  _ConstJudge(this.verdict);

  final JudgeVerdict verdict;

  @override
  Future<(int, bool)> judgeIntentScore(String query) async => (50, false);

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
  }) async => verdict;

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
  }) async => verdict;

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
        '${Directory.systemTemp.path}/v21jf_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
    thumbDir = Directory.systemTemp.createTempSync('thumbs_v21jf');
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

  /// 语料：p1 仅文本通道（ocrFullVec e1 + OCR 文本，无视觉向量——不进
  /// 视觉池，只能走 confirmText 判定点），p2 仅视觉（e0，无文本向量无
  /// OCR——只能走窗判 confirm 判定点）。两图都有缩略图。
  void seedCorpus() {
    void seedPhoto(String pid, {required bool withVisVec}) {
      final f = File('${thumbDir.path}/$pid.jpg');
      f.writeAsBytesSync(List.filled(8, 7));
      db.photoMeta.upsert(PhotoMeta(
        id: pid,
        path: '/x/$pid.jpg',
        sha256: 'sha_$pid',
        thumbPath: f.path,
        timeSource: TimeSource.none,
        modality: MediaModality.photo,
        createdAt: DateTime.now(),
      ));
      if (withVisVec) db.visualVec.upsert(pid, axis(0));
    }
    seedPhoto('p1', withVisVec: false);
    seedPhoto('p2', withVisVec: true);
    db.ocrFullVec.upsert('p1', Float32List(1024)..[1] = 1.0);
    db.ocrMeta.upsert(const OcrRow(
      photoId: 'p1',
      text: '猫在窗台上',
      density: 0.1,
      nBlocks: 1,
      status: 'done',
      source: 'test',
    ));
  }

  V21Runner runnerWith(NoResultJudge judge) => V21Runner(
        db: db,
        tongyi: _CountingTongyi(),
        textEmb: _CountingTextEmb(),
        intentJudge: judge,
        mainJudge: judge,
      );

  test('判官故障（answer==null）不假 no_result：两判定点候选保留+degraded/judge_fail', () async {
    seedCorpus();
    final r = await runnerWith(_ConstJudge(const JudgeVerdict(answer: null)))
        .run('猫');
    expect(r.degraded, isTrue, reason: '判官故障必须标 degraded，不得冒称已验证');
    expect(r.cause, 'judge_fail');
    expect(r.verdict, 'degraded',
        reason: '有保留候选时 verdict=degraded（v3 _vectorOnly 同款）');
    expect(r.items.map((i) => i.photoId), containsAll(['p1', 'p2']),
        reason: 'p1 仅文本通道（独立锁 confirmText 点）、p2 仅视觉通道'
            '（独立锁窗判点）——任一判定点单独回归丢弃候选都会令本断言失败');
  });

  test('判官真否决（answer==no）照旧过滤：假 no_result 语义不变', () async {
    seedCorpus();
    final r = await runnerWith(_ConstJudge(const JudgeVerdict(answer: 'no')))
        .run('猫');
    expect(r.items, isEmpty);
    expect(r.verdict, 'no_result');
    expect(r.degraded, isFalse);
    expect(r.cause, isNull, reason: '真否决不是链路降级，不得误标 judge_fail');
  });
}
