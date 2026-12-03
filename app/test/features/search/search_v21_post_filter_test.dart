/// v21 出口收口单测（#57）：软删/墓碑照片不得进搜索结果——v2.1 双通道池
/// 与 dedup 组展开的派生行在照片回收后仍可命中，出口按 photo_meta 活行
/// （deleted=0）统一过滤；时间窗收口在存活过滤之后。经 postProcessV21
/// （search() v21 分支的实际出口函数）覆盖。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart'
    show V21SearchAdapter;
import 'package:juyue_album/features/search/time_query.dart';

class _FakeEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async => Float32List(8);

  @override
  Future<Float32List> embedOne(File thumb) async => Float32List(8);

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
}

/// A5：捕获 extraTimeWindows 的假服务（适配器转发断言用，不走真实链）。
class _RecordingService extends SearchService {
  _RecordingService(AppDatabase db)
      : super(db: db, embedder: _FakeEmbedder());
  List<TimeWindow>? last;
  @override
  Future<SearchResult> search(String query,
      {String mode = 'v21', String? seatMode,
      List<TimeWindow>? extraTimeWindows}) async {
    last = extraTimeWindows;
    return SearchResult(
      query: query,
      verdict: 'ok',
      items: const [],
      imagesSent: 0,
      cacheHits: 0,
      tier: 'unit',
      degraded: false,
    );
  }
}

void main() {
  late AppDatabase db;
  late File tmp;

  setUp(() {
    tmp = File(
        '${Directory.systemTemp.path}/v21pf_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
  });

  tearDown(() {
    db.close();
    tmp.deleteSync();
  });

  void seedPhoto(String id, {DateTime? exif}) {
    db.photoMeta.upsert(PhotoMeta(
      id: id,
      path: '/$id.jpg',
      sha256: 'sha_$id',
      exifTime: exif,
      modality: MediaModality.photo,
    ));
  }

  SearchResult fakeResult(List<SearchItem> items) => SearchResult(
        query: '测试',
        verdict: items.isEmpty ? 'no_result' : 'ok',
        items: items,
        imagesSent: 3,
        cacheHits: 0,
        tier: 'tier1',
        degraded: false,
        mode: 'v21',
      );

  test('软删/墓碑照片不进 v21 结果，组展开成员同一门槛', () {
    seedPhoto('pLive');
    seedPhoto('pSoft');
    seedPhoto('pGhost');
    db.photoMeta.markDeleted(['pSoft', 'pGhost']);
    db.photoMeta.hideForever(['pGhost']); // 1→2 墓碑
    final r = fakeResult([
      const SearchItem(photoId: 'pGhost', score: 0.9),
      const SearchItem(photoId: 'pSoft', score: 0.8, source: 'group'),
      const SearchItem(photoId: 'pLive', score: 0.7),
    ]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, null);
    expect(out.items.map((i) => i.photoId), ['pLive']);
    expect(out.verdict, 'ok');
    expect(out.imagesSent, 3); // 透传字段不丢
    expect(out.mode, 'v21');
  });

  // ---- A5（2026-11-15）：windowDropped 窗前后差值 + 适配器通道转发 ----

  test('A5：窗滤差值落 windowDropped（窗内保序保留、窗外丢弃）', () {
    seedPhoto('pIn1', exif: DateTime(2026, 1, 10));
    seedPhoto('pIn2', exif: DateTime(2026, 1, 20));
    seedPhoto('pOut1', exif: DateTime(2025, 1, 10));
    seedPhoto('pOut2', exif: DateTime(2026, 3, 1));
    final windows = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31, 23, 59, 59), '一月'),
    ];
    final r = fakeResult([
      const SearchItem(photoId: 'pIn1', score: 0.9),
      const SearchItem(photoId: 'pOut1', score: 0.85),
      const SearchItem(photoId: 'pIn2', score: 0.8),
      const SearchItem(photoId: 'pOut2', score: 0.7),
    ]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, windows);
    expect(out.items.map((i) => i.photoId), ['pIn1', 'pIn2']); // 保序
    expect(out.verdict, 'ok');
    expect(out.windowDropped, 2);
  });

  test('A5：全被窗滤空 → no_result 但差值照报（模型可放宽重试）', () {
    seedPhoto('pOut', exif: DateTime(2025, 1, 10));
    final windows = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31, 23, 59, 59), '一月'),
    ];
    final r = fakeResult([const SearchItem(photoId: 'pOut', score: 0.9)]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, windows);
    expect(out.items, isEmpty);
    expect(out.verdict, 'no_result');
    expect(out.windowDropped, 1);
  });

  test('A5：无窗检索 windowDropped 恒 0（字段语义不污染无窗路径）', () {
    seedPhoto('pLive');
    final r = fakeResult([const SearchItem(photoId: 'pLive', score: 0.9)]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, null);
    expect(out.windowDropped, 0);
  });

  test('A5：V21SearchAdapter 把 extraTimeWindows 原样转发 SearchService（通道钉死）', () async {
    final svc = _RecordingService(db);
    final w = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31, 23, 59, 59), '一月'),
    ];
    await V21SearchAdapter(svc).search('海', extraTimeWindows: w);
    expect(svc.last, same(w));
  });

  test('活行过滤后全空：如实 no_result，不带死 id 出口', () {
    seedPhoto('pDead');
    db.photoMeta.markDeleted(['pDead']);
    final r = fakeResult([const SearchItem(photoId: 'pDead', score: 0.9)]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, null);
    expect(out.items, isEmpty);
    expect(out.verdict, 'no_result');
  });

  test('时间窗收口在存活过滤之后：死 id 不参与窗口判定', () {
    seedPhoto('pIn', exif: DateTime(2026, 1, 10));
    seedPhoto('pOut', exif: DateTime(2025, 1, 10));
    seedPhoto('pDead', exif: DateTime(2026, 1, 10));
    db.photoMeta.markDeleted(['pDead']);
    final windows = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31), '一月'),
    ];
    final r = fakeResult([
      const SearchItem(photoId: 'pIn', score: 0.9),
      const SearchItem(photoId: 'pOut', score: 0.8),
      const SearchItem(photoId: 'pDead', score: 0.85),
    ]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, windows);
    expect(out.items.map((i) => i.photoId), ['pIn']);
    expect(out.verdict, 'ok');
  });

  SearchResult degradedResult(List<SearchItem> items) => SearchResult(
        query: '测试',
        verdict: 'degraded',
        items: items,
        imagesSent: 3,
        cacheHits: 0,
        tier: 'tier1',
        degraded: true,
        mode: 'v21',
        cause: 'judge_fail',
      );

  test('判官故障降级结果时间窗后仍存活：verdict 保持 degraded 不覆写 ok', () {
    seedPhoto('pIn', exif: DateTime(2026, 1, 10));
    final windows = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31), '一月'),
    ];
    final r = degradedResult([const SearchItem(photoId: 'pIn', score: 0.9)]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, windows);
    expect(out.items.map((i) => i.photoId), ['pIn']);
    expect(out.verdict, 'degraded',
        reason: '候选未经验证，verdict 不得在出口覆写回 ok（矛盾字段）');
    expect(out.degraded, isTrue);
    expect(out.cause, 'judge_fail');
  });

  test('降级结果窗内全灭：verdict 如实 no_result，degraded/cause 透传不丢', () {
    seedPhoto('pOut', exif: DateTime(2025, 1, 10));
    final windows = [
      TimeWindow(DateTime(2026, 1, 1), DateTime(2026, 1, 31), '一月'),
    ];
    final r = degradedResult([const SearchItem(photoId: 'pOut', score: 0.9)]);
    final out = SearchService(db: db, embedder: _FakeEmbedder())
        .postProcessV21(r, windows);
    expect(out.items, isEmpty);
    expect(out.verdict, 'no_result');
    expect(out.degraded, isTrue, reason: '降级标记透传：空结果也须可归因');
    expect(out.cause, 'judge_fail');
  });
}
