/// v21 时间窗前置回归（2026-11-14 S4）：timeWindows 非空时语料在折叠/排名
/// 前先按 EXIF 窗内过滤——窗外照片不得把真目标按余弦挤出判官候选池（原
/// 窗过滤只在出口 postProcessV21，池已裁完为时已晚）。判别性：目标余弦
/// 排名低于全部窗外照片、恰好被 visSeats 席位切掉——只靠出口后置过滤时
/// 池里全是窗外照片，结果必空（假 no_result）；前置后目标入池必命中。
/// 无窗检索不变：同语料不传 timeWindows，窗外照片照常出结果（前置跳过）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/embedding/text_emb_v3.dart';
import 'package:juyue_album/data/embedding/tongyi_embedding.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/retrieval_v21.dart';
import 'package:juyue_album/features/search/time_query.dart';

class _VisAxisTongyi implements TongyiEmbeddingClient {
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

class _TxtAxisEmb implements TextEmbV3Client {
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

/// 判官脚本：全按「是(1,2,3)」定值返回——窗内候选照单全收。
class _YesJudge implements NoResultJudge {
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
  }) async =>
      const JudgeVerdict(answer: 'yes', hitIndexes: [1, 2, 3]);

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
  }) async =>
      const JudgeVerdict(answer: 'yes', hitIndexes: [1, 2, 3]);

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
        '${Directory.systemTemp.path}/v21wp_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
    thumbDir = Directory.systemTemp.createTempSync('thumbs_v21wp');
  });

  tearDown(() {
    db.close();
    if (tmp.existsSync()) tmp.deleteSync();
    thumbDir.deleteSync(recursive: true);
  });

  final oct2026 = TimeWindow(
    DateTime(2026, 10, 1),
    DateTime(2026, 10, 31, 23, 59, 59),
    '上个月',
  );

  /// 语料：pTarget=窗内真目标（EXIF 2026-10-15），视觉向量与 query 夹角
  /// 使 cos=0.8——低于全部窗外照片（cos=1.0），恰好排在 visSeats(20) 席位
  /// 之外；20 张窗外照片（EXIF 2026-06-01，其中一张无 EXIF）把池占满。
  void seedCorpus() {
    void seedPhoto(String pid, {DateTime? exif, required Float32List vis}) {
      final f = File('${thumbDir.path}/$pid.jpg');
      f.writeAsBytesSync(List.filled(8, 7));
      db.photoMeta.upsert(PhotoMeta(
        id: pid,
        path: '/x/$pid.jpg',
        sha256: 'sha_$pid',
        thumbPath: f.path,
        exifTime: exif,
        timeSource: exif == null ? TimeSource.none : TimeSource.exif,
        modality: MediaModality.photo,
        createdAt: DateTime(2026, 1, 1),
      ));
      db.visualVec.upsert(pid, vis);
    }

    Float32List cos08() {
      // 归一化 (0.8, 0.6)：cos(query=axis0, v)=0.8，高于 visFloor(0.14)
      // 但低于窗外照片的 1.0——判别性排名锚。
      final v = Float32List(AppConfig.embeddingDim);
      v[0] = 0.8;
      v[1] = 0.6;
      return v;
    }

    Float32List cos10() {
      final v = Float32List(AppConfig.embeddingDim);
      v[0] = 1.0;
      return v;
    }

    seedPhoto('pTarget', exif: DateTime(2026, 10, 15), vis: cos08());
    for (var i = 0; i < 20; i++) {
      seedPhoto(
        'pOut${i.toString().padLeft(2, '0')}',
        // pOut00 无 EXIF：inAnyWindow(null)=false，窗内必剔、无窗照常参与
        exif: i == 0 ? null : DateTime(2026, 6, 1),
        vis: cos10(),
      );
    }
  }

  V21Runner runner() => V21Runner(
        db: db,
        tongyi: _VisAxisTongyi(),
        textEmb: _TxtAxisEmb(),
        intentJudge: _YesJudge(),
        mainJudge: _YesJudge(),
      );

  test('窗外照片占满席位时窗内真目标仍命中：前置过滤生效（后置-only 必空）',
      () async {
    seedCorpus();
    final r = await runner().run('猫', mode: 'visual', timeWindows: [oct2026]);
    expect(r.items.map((i) => i.photoId), ['pTarget'],
        reason: '目标 cos=0.8 排名 21/21 被 visSeats=20 切席——无前置时池内'
            '全是窗外照片，出口窗过滤后必空；前置后目标入池且判官放行');
    expect(r.verdict, 'ok');
    expect(r.degraded, isFalse);
  });

  test('无窗检索不变：同语料不传 timeWindows，窗外照片照常出结果', () async {
    seedCorpus();
    final r = await runner().run('猫', mode: 'visual');
    final outIds = [for (var i = 0; i < 20; i++) 'pOut${i.toString().padLeft(2, '0')}'];
    expect(r.items.map((i) => i.photoId),
        containsAll([...outIds, 'pTarget']),
        reason: '前置必须跳过（timeWindows==null 短路）——窗外照片未被剔除，'
            '命中率 1.0 触发扩容轮后全语料命中');
  });
}
