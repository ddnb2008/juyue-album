/// F2：模型把注入的参照事实整串拼进 photo_id 时，工具层按会话参照兜底。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_similar.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

void main() {
  test('resolvePhotoIdArg：空/空白取隐式参照，普通 id 原样', () {
    expect(resolvePhotoIdArg(null, 'ref1'), 'ref1');
    expect(resolvePhotoIdArg('', 'ref1'), 'ref1');
    expect(resolvePhotoIdArg('   ', 'ref1'), 'ref1');
    expect(resolvePhotoIdArg('plain-id', 'ref1'), 'plain-id');
    expect(resolvePhotoIdArg('  plain-id  ', 'ref1'), 'plain-id');
  });

  test('resolvePhotoIdArg：参照标记（含 id 或仅标记）一律取隐式参照', () {
    expect(resolvePhotoIdArg('当前参照照片 ref1 SYNTH-REF-n1', 'ref2'), 'ref2');
    expect(resolvePhotoIdArg('SYNTH-REF-n1', 'ref2'), 'ref2');
    expect(resolvePhotoIdArg('当前参照照片', 'ref2'), 'ref2');
  });

  test('resolvePhotoIdArg：隐式参照为 null 时归一为空串', () {
    expect(resolvePhotoIdArg(null, null), '');
    expect(resolvePhotoIdArg('   ', null), '');
    expect(resolvePhotoIdArg('当前参照照片 ref1 SYNTH-REF-n1', null), '');
    expect(resolvePhotoIdArg('plain-id', null), 'plain-id');
  });

  test('findSimilar：模型把参照标记整串拼进 photo_id 时按隐式参照找相似且不回显标记', () async {
    final db = tempDb();
    for (final id in ['ref', 'near']) {
      db.photoMeta.upsert(h.makePhoto(id));
    }
    final v = Float32List(4)..[0] = 1.0;
    v[1] = 0.5;
    db.visualVec.upsert('ref', v);
    db.visualVec.upsert('near', v);
    final search = _CaptureSearch();
    final deps = ToolDeps(db: db, search: search)
      ..implicitPhotoId = 'ref';
    final out = await findSimilar(
        {'photo_id': '当前参照照片 ref SYNTH-REF-n1'}, deps);
    expect(search.rounds, 1, reason: '标记参数须兜底到参照图，不能走校验错误');
    expect(out.candidateIds, ['near'], reason: '结果须排除隐式参照图自身');
    expect(out.text, isNot(contains('当前参照照片')));
    expect(out.text, isNot(contains('SYNTH-REF')));
  });

  test('findSimilar：带标记但本轮无参照 → 专用错误且不回显标记', () async {
    final db = tempDb();
    final deps = ToolDeps(db: db, search: _CaptureSearch());
    final out = await findSimilar(
        {'photo_id': '当前参照照片 ref SYNTH-REF-n1'}, deps);
    expect(out.text, '校验错误：本轮没有参照照片，请先用 query_photos 找到照片再传 photo_id');
    expect(out.text, isNot(contains('SYNTH-REF')));
    expect(out.candidateIds, isEmpty);
  });
}

/// 只记调用次数、返回一张命中；findSimilar 排除自身后剩 near。
class _CaptureSearch implements PhotoSearch {
  int rounds = 0;

  @override
  Future<SearchResult> search(String query,
          {String? seatMode, List<TimeWindow>? extraTimeWindows}) =>
      throw StateError('本测试不应触发文本检索');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
      {String space = 'visual'}) async {
    rounds++;
    return SearchResult(
      query: '',
      verdict: 'ok',
      items: [
        SearchItem(photoId: 'ref', score: 1.0, source: 'mock'),
        SearchItem(photoId: 'near', score: 0.9, source: 'mock'),
      ],
      imagesSent: 0,
      cacheHits: 0,
      tier: 'unit',
      degraded: false,
    );
  }
}
