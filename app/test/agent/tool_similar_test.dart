/// T6（2026-11-14）：find_similar 图搜图工具。
/// 种子向量假 DB 测：排除自身、排序合理性、ocr_full_vec 回退、错误路径、
/// 注册计数（18→19）。检索打分走 SearchService.searchByVector 真路径
/// （V21SearchAdapter 转发，无网络——向量入口零 API 调用）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';
import 'package:juyue_album/features/search/search_service.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('tool_similar_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(
      db: db,
      search: V21SearchAdapter(SearchService(db: db, embedder: _FakeEmbedder())),
    );
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<ToolOutcome> call(Map<String, dynamic> args) {
    final def =
        buildAgentTools().firstWhere((t) => t.name == 'find_similar');
    return def.handler(args, deps);
  }

  void seedPhoto(String id) {
    db.photoMeta.upsert(PhotoMeta(
      id: id,
      path: '/tmp/$id.jpg',
      sha256: 'sha-$id',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 16),
    ));
  }

  /// cos(q, [1, b, 0, …]) = 1 / sqrt(1 + b²)，序由 b 递增完全决定。
  /// visual_vec 维度无关用 4 维；ocr_full_vec 的 DAO load 按 1024 维解码，
  /// 文本行必须落全 1024 维。
  void seedVec(String id, double b, {String table = 'visual'}) {
    final v = Float32List(table == 'visual' ? 4 : 1024);
    v[0] = 1.0;
    v[1] = b;
    if (table == 'visual') {
      db.visualVec.upsert(id, v);
    } else {
      db.ocrFullVec.upsert(id, v);
    }
  }

  test('找相似：排除参照图自身，排序按余弦降序，floor 之外不入列', () async {
    for (final id in ['q', 'pNear', 'pMid', 'pLow', 'pZero', 'pNeg']) {
      seedPhoto(id);
    }
    // q 自身也进语料（cos=1 恒榜首）——必须被工具排除。
    seedVec('q', 0.0);
    seedVec('pNear', 0.5); // cos≈0.894
    seedVec('pMid', 1.0); // cos≈0.707
    seedVec('pLow', 3.0); // cos≈0.316（> visFloor 0.14）
    seedVec('pZero', 100.0); // cos≈0.01（< floor，剔除）
    db.visualVec.upsert(
        'pNeg', Float32List.fromList([-1.0, 0.0, 0.0, 0.0])); // cos=-1 剔除

    final out = await call({'photo_id': 'q'});
    final ids = out.candidateIds!;
    expect(ids, ['pNear', 'pMid', 'pLow'],
        reason: '排除自身 + 余弦降序 + floor 剔除');
    expect(ids, isNot(contains('q')));
    expect(out.showPhotoIds, ['pNear', 'pMid', 'pLow']);
    expect(out.text, contains('相似照片 3 张'));
    expect(out.text, contains('视觉向量'));
    expect(out.text, contains('相似度 0.89'));
  });

  test('参照图无 visual_vec → 回退 ocr_full_vec（文本空间），回复注明', () async {
    for (final id in ['q', 'd1', 'd2']) {
      seedPhoto(id);
    }
    // q 只落 ocr_full_vec（1024 维 DAO 按行解码；OCR 表同用 4 维小向量——
    // OcrFullVecDao expectedDim 只约束 load 解码维度，upsert/loadAll 走
    // 原始字节，同表内维度自洽即可）。
    seedVec('q', 0.0, table: 'text');
    seedVec('d1', 0.2, table: 'text');
    seedVec('d2', 5.0, table: 'text'); // cos≈0.2 < textFloor 0.20 → 剔

    final out = await call({'photo_id': 'q'});
    expect(out.candidateIds, ['d1']);
    expect(out.text, contains('OCR 文字向量（该照片缺视觉向量）'));
  });

  test('错误路径：缺参 / id 不存在 / 软删照片', () async {
    final missing = await call({});
    expect(missing.text, contains('校验错误：photo_id 不能为空'));
    expect(missing.candidateIds, isEmpty);

    final ghost = await call({'photo_id': 'p404'});
    expect(ghost.text, contains('不存在'));
    expect(ghost.text, contains('禁止编造 id'));
    expect(ghost.candidateIds, isEmpty);

    seedPhoto('pDel');
    db.photoMeta.markDeleted(['pDel']);
    final deleted = await call({'photo_id': 'pDel'});
    expect(deleted.text, contains('不存在'));
    expect(deleted.candidateIds, isEmpty);
  });

  test('参照图两表都无向量：友好提示，不出空候选假象', () async {
    seedPhoto('pNoVec');
    final out = await call({'photo_id': 'pNoVec'});
    expect(out.text, contains('还没有特征向量'));
    expect(out.candidateIds, isEmpty);
  });

  test('结果只有自己 = 如实说无相似（候选显式清空）', () async {
    seedPhoto('alone');
    seedVec('alone', 0.0);
    final out = await call({'photo_id': 'alone'});
    expect(out.text, contains('没有找到与这张相似的照片（已排除参照图自身；当前没有达到相似度门槛的照片）'));
    expect(out.candidateIds, isEmpty);
    expect(out.showPhotoIds, isEmpty);
  });

  test('软删/墓碑照片不进相似结果（活行过滤），维异向量跳过不崩', () async {
    for (final id in ['q', 'pLive', 'pSoft']) {
      seedPhoto(id);
    }
    seedVec('q', 0.0);
    seedVec('pLive', 0.5);
    seedVec('pSoft', 0.3);
    db.photoMeta.markDeleted(['pSoft']);
    // 异维脏向量（换模中途残留）：跳过而非崩。
    db.visualVec.upsert('pOdd', Float32List.fromList([1.0, 0.0]));

    final out = await call({'photo_id': 'q'});
    expect(out.candidateIds, ['pLive']);
    expect(out.candidateIds, isNot(contains('pSoft')));
  });

  test('dedup 组：单元折叠后组员随代表同分出列', () async {
    for (final id in ['q', 'keep', 'dup1']) {
      seedPhoto(id);
    }
    seedVec('q', 0.0);
    seedVec('keep', 0.5);
    seedVec('dup1', 0.5); // 同向量 → 与代表同 unit 同分
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: 'dup1', keepId: 'keep', stage: 's2'),
    ]);

    final out = await call({'photo_id': 'q'});
    // 组展开：keep（similar）+ dup1（group）。
    expect(out.candidateIds, ['keep', 'dup1']);
    expect(out.showPhotoIds, ['keep', 'dup1']);
  });

  test('B1-6：find_similar 空结果句沿用 B1-2 统一文案，不重复追加快照句', () async {
    seedPhoto('aloneB16');
    seedVec('aloneB16', 0.0);
    final out = await call({'photo_id': 'aloneB16'});
    expect(out.text, contains(
        '没有找到与这张相似的照片（已排除参照图自身；当前没有达到相似度门槛的照片）'));
    expect(out.text, isNot(contains('查重结果是当前快照')));
  });

  test('T4：find_similar 仅去重组展开时出清理行动提示，无组/已忽略不出', () async {
    for (final id in ['q', 'keep', 'dup1']) {
      seedPhoto(id);
      seedVec(id, id == 'q' ? 0.0 : 0.5);
    }
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: 'dup1', keepId: 'keep', stage: 's2'),
    ]);
    final grouped = await call({'photo_id': 'q'});
    expect(grouped.text, contains('发现 1 组重复'));
    expect(grouped.text, contains('propose_cleanup'));

    db.agentMemory.upsert('ignored:t4', '重复截图');
    final ignored = await call({'photo_id': 'q'});
    expect(ignored.text, isNot(contains('propose_cleanup')));
  });

  test('T4：find_similar 同组两成员只报 1 组（非按成员数虚报）', () async {
    for (final id in ['q', 'keep', 'dup1', 'dup2']) {
      seedPhoto(id);
      seedVec(id, id == 'q' ? 0.0 : 0.5);
    }
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: 'dup1', keepId: 'keep', stage: 's2'),
      MergeGroup(memberId: 'dup2', keepId: 'keep', stage: 's2'),
    ]);

    final out = await call({'photo_id': 'q'});
    expect(out.candidateIds, containsAll(['keep', 'dup1', 'dup2']));
    expect(out.text, contains('发现 1 组重复'));
    expect(out.text, isNot(contains('发现 3 组重复')));
  });

  test('T4：find_similar 无去重组员时不出行', () async {
    seedPhoto('q');
    seedPhoto('solo');
    seedVec('q', 0.0);
    seedVec('solo', 0.5);
    final out = await call({'photo_id': 'q'});
    expect(out.candidateIds, ['solo']);
    expect(out.text, isNot(contains('propose_cleanup')));
  });

  test('隐式参照：缺 photo_id 时用会话参照 id 找相似（详情页/这张）', () async {
    for (final id in ['ref', 'near', 'far']) {
      seedPhoto(id);
      seedVec(id, id == 'ref' ? 0.0 : id == 'near' ? 0.5 : 100.0);
    }
    // 有参照：缺参不报错，按参照图出相似（排除自身）。
    deps.implicitPhotoId = 'ref';
    final out = await call({});
    expect(out.candidateIds, ['near']);
    expect(out.text, contains('相似照片 1 张'));
    // 显式 photo_id 优先于隐式参照。
    final explicit = await call({'photo_id': 'near'});
    expect(explicit.candidateIds, contains('ref'));
    expect(explicit.candidateIds, isNot(contains('near')));
  });

  test('无参照时缺 photo_id 保持原校验错误（行为逐字节不变）', () async {
    deps.implicitPhotoId = null;
    final out = await call({});
    expect(out.text, '校验错误：photo_id 不能为空');
    expect(out.candidateIds, isEmpty);
  });

  test('软删的隐式参照照片走原无效 id 错误路径', () async {
    seedPhoto('gone');
    db.photoMeta.markDeleted(['gone']);
    deps.implicitPhotoId = 'gone';
    final out = await call({});
    expect(out.text, contains('不存在'));
    expect(out.text, contains('禁止编造 id'));
  });

  test('注册计数 21（18→19→B3 U1 +share_photos→T10 +suggest_action）且 find_similar 在册（只读单参）', () {
    final tools = buildAgentTools();
    expect(tools.length, 21);
    final t = tools.firstWhere((t) => t.name == 'find_similar');
    expect(t.statusLabel, '找相似');
    // 隐式参照批：photo_id 改可选（缺参走会话参照兜底，无参照仍校验错误）。
    expect(t.parameters['required'], isEmpty);
    expect(
      (t.parameters['properties'] as Map).keys,
      contains('photo_id'),
    );
  });

  test('B3-9：恰好 kShowCap 张时回执含本次已展示数，超帽旧披露保留', () async {
    seedPhoto('q');
    seedVec('q', 0.0);
    for (var i = 1; i <= 12; i++) {
      seedPhoto('s$i');
      seedVec('s$i', 0.001 * i);
    }
    final exact = await call({'photo_id': 'q'});
    expect(exact.candidateIds!.length, equals(12));
    expect(exact.showPhotoIds.length, equals(12));
    expect(exact.text, contains('（本次已展示 12 张）'));
    expect(exact.text, isNot(contains('显示前 12')),
        reason: '恰好上限时旧超帽披露不该出');

    // 超帽：旧披露继续有效，展示数仍报真实 kShowCap 张。
    seedPhoto('s13');
    seedVec('s13', 0.013);
    final over = await call({'photo_id': 'q'});
    expect(over.candidateIds!.length, equals(13));
    expect(over.text, contains('显示前 12，共 13'));
    expect(over.text, contains('（本次已展示 12 张）'));
  });

}
