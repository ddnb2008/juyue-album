import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/features/agent/agent_tools.dart';

PhotoSearch noSearch() => _NoSearch();

class _NoSearch implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      throw StateError('本测试不应触发检索');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}

PhotoSearch mockSearchReturning15() => _MockSearch(15);

PhotoSearch mockSearchReturning5() => _MockSearch(5);

class _MockSearch implements PhotoSearch {
  final int count;
  _MockSearch(this.count);

  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    return SearchResult(
      query: query,
      verdict: 'ok',
      items: List.generate(count, (i) => SearchItem(photoId: 'p$i', score: 0.9, source: 'mock')),
      imagesSent: 0,
      cacheHits: 0,
      tier: 'v3',
      degraded: false,
    );
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}

// ---- T16③：四个 tool 测试文件（query/search/organize/people）共享 fixture ----

/// 四文件 makePhoto 的收敛点（isFavorite/deleted/sha256 三形参吸收原三处差异；
/// path/sha/时间惯例与原四份逐字段同值）。
PhotoMeta makePhoto(
  String id, {
  bool isFavorite = false,
  bool deleted = false,
  String? sha256,
}) =>
    PhotoMeta(
      id: id,
      path: '/tmp/$id.jpg',
      sha256: sha256 ?? 'sha-$id',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 16),
      isFavorite: isFavorite,
      deleted: deleted,
    );

/// makeFace 收敛点：query 侧传 eyeRatio: 0.30（原硬编码），people 侧走默认 1.0
/// （FaceRow 构造默认，与原 people 版省略形参同值）。
FaceRow makeFace(String id, String photoId, String personId,
        {double eyeRatio = 1.0}) =>
    FaceRow(
      id: id,
      photoId: photoId,
      personId: personId,
      vec: Float32List(512),
      score: 0.9,
      bbox: [0, 0, 100, 100],
      eyeRatio: eyeRatio,
    );

/// `ToolDeps(db: db, search: noSearch())` 四文件 58 处的单点化。
ToolDeps toolDeps(AppDatabase db) => ToolDeps(db: db, search: noSearch());
