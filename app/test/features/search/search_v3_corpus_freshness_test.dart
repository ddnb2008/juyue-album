// 语料新鲜度回归（#112）：SearchService 是进程长存单例，v3 语料缓存
// （旧 _corpus 字段）在 enrich 新增向量 / 模型迁移清表 / 本地模式清库后
// 永不失效——新照片对 v3 检索永久不可见，直到重启 App。修法=语料逐次
// 新载（与 v21 链 retrieval_v21 逐次 loadAll 同契约）。
//
// 本测试锁定：首次搜索后再入库的新向量，第二次搜索立即可见。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/features/search/search_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late File tmp;
  late Directory thumbDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = File(
        '${Directory.systemTemp.path}/v3corpus_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
    thumbDir = await Directory.systemTemp.createTemp('thumbs_v3corpus');
  });

  tearDown(() {
    db.close();
    if (tmp.existsSync()) tmp.deleteSync();
    thumbDir.deleteSync(recursive: true);
  });

  Float32List vecFor(List<double> comps) {
    final v = Float32List(AppConfig.embeddingDim);
    for (var k = 0; k < comps.length; k++) {
      v[k] = comps[k];
    }
    return v;
  }

  // '狗' → b 方向；其余 → a 方向（两组近正交）。
  void seedPhoto(String id, List<double> comps) {
    db.visualVec.upsert(id, vecFor(comps));
    final f = File('${thumbDir.path}/$id.jpg');
    f.writeAsBytesSync(List.filled(8, id.hashCode % 256));
    db.photoMeta.upsert(PhotoMeta(
      id: id,
      path: '/x/$id.jpg',
      sha256: 'sha_$id',
      thumbPath: f.path,
      timeSource: TimeSource.none,
      modality: MediaModality.photo,
      createdAt: DateTime.now(),
    ));
  }

  test('首次搜索后新增向量对下一次搜索立即可见（语料不陈旧）', () async {
    seedPhoto('a1', [1.0, 0.02, 0.02, 0.02, 0.02]);
    final svc = SearchService(
      db: db,
      embedder: _QueryAwareEmbedder(),
      judge: _AllYesJudge(),
    );

    // 第一次搜索：命中 a1（此时旧实现把语料缓存进进程长存字段）。
    final r1 = await svc.search('猫', mode: 'v3');
    expect(r1.items.map((i) => i.photoId), contains('a1'));

    // 模拟 enrich 之后入库的新照片 b1（b 方向向量）。
    seedPhoto('b1', [0.02, 1.0, 0.02, 0.02, 0.02]);

    // 第二次搜索：b1 必须立即可见（旧缓存实现 → 永远只见 a1 → 丢 b1）。
    final r2 = await svc.search('狗', mode: 'v3');
    expect(r2.items.map((i) => i.photoId), contains('b1'),
        reason: '首次搜索后入库的向量必须进入下一次检索语料');
  });
}

/// 按 query 文本取向量的假嵌入器：'狗' → b 方向，其余 → a 方向。
class _QueryAwareEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async {
    if (text.contains('狗')) {
      return Float32List.fromList(
          _pad([0.02, 1.0, 0.02, 0.02, 0.02]));
    }
    return Float32List.fromList(_pad([1.0, 0.02, 0.02, 0.02, 0.02]));
  }

  List<double> _pad(List<double> comps) {
    final out = List<double>.filled(AppConfig.embeddingDim, 0.0);
    for (var k = 0; k < comps.length; k++) {
      out[k] = comps[k];
    }
    return out;
  }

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
  Future<Float32List> embedOne(File thumb) async =>
      throw UnimplementedError('embedOne not needed in test');
}

/// 全 yes 判官（visual 意图，窗内全命中）。
class _AllYesJudge implements NoResultJudge {
  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      JudgeVerdict(
          answer: 'yes',
          hitIndexes: List.generate(imagesBase64.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      JudgeVerdict(
          answer: 'yes',
          hitIndexes: List.generate(pids.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      true;
}
