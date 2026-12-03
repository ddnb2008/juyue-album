/// 2026-11-17 v5 两起真案离线回放（数据全合成，零用户原文入仓）：
/// ① 六张文档跨误导簇，旧行为只读 4 张 → 新行为 query_photos 源数据内联全部 6 张。
/// ② 3090 字文档 OCR 曾在 2000 字截断 → 新行为 get_photo_details 全文可达。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_query.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';
import 'package:juyue_album/features/search/search_service.dart'
    show SearchItem, SearchResult;
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/features/agent/tool_impl_view.dart';

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

/// 合成文本尾部标记：位置必须落在 2000 之后，复现旧 2000 字截断误诊。
const String _kTailMarker = 'SYNTH-CONTRACT-CLAUSE-10-DISPUTE-SIGN';
const int _kOldTruncationPoint = 2000;

/// 用合成段落拼出指定字符数；marker 放尾部验证全文可达。
String _synthOcr(int length, String marker) {
  if (length < marker.length) throw ArgumentError('length < marker');
  final unit = 'SYNTH-BLOCK-$marker-';
  final repeats = (length - marker.length) ~/ unit.length;
  final padding = 'X' * (length - repeats * unit.length - marker.length);
  return unit * repeats + padding + marker;
}

void main() {
  late AppDatabase db;
  late ToolDeps deps;

  setUp(() {
    db = tempDb();
    deps = h.toolDeps(db);
  });

  /// 六图回放：OCR 长度取自真案数值，内容/簇名全合成。
  /// 簇分布 4/1/1；两张单图簇故意取与「词汇表」无关的误导名。
  void seedSixDocs() {
    const ids = ['v1', 'v2', 'v3', 'v4', 'v5', 'v6'];
    const lengths = [272, 268, 239, 219, 294, 294];
    const clusters = ['cV4', 'cV4', 'cV4', 'cV4', 'cProj', 'cSafety'];
    for (var i = 0; i < ids.length; i++) {
      db.photoMeta.upsert(PhotoMeta(
        id: ids[i],
        path: '/tmp/${ids[i]}.jpg',
        sha256: 'sha-${ids[i]}',
        modality: MediaModality.document,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 2 + i),
      ));
      db.ocrMeta.upsert(OcrRow(
        photoId: ids[i],
        text: _synthOcr(lengths[i], 'SYNTH-VOCAB-Q${i + 1}'),
        density: 0.5,
        nBlocks: 3,
        status: 'done',
        source: 'synthetic-replay',
      ));
      db.db.execute(
        'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.1)',
        [ids[i], clusters[i]],
      );
    }
    for (final (cid, name) in [
      ('cV4', 'SYNTH-VOCAB-GROUP'),
      ('cProj', 'SYNTH-PROJECTOR-SCREEN'),
      ('cSafety', 'SYNTH-SAFETY-INSPECTION'),
    ]) {
      db.db.execute(
        'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) '
        'VALUES (?, ?, ?, X\'\', 1, 0)',
        [cid, name, cid == 'cV4' ? 4 : 1],
      );
    }
  }

  test('v5回放：六图跨误导簇，query_photos 内联 ALL 6 OCR 全文', () async {
    seedSixDocs();

    final out = await queryPhotos({'domain': 'document'}, deps);
    for (var i = 1; i <= 6; i++) {
      expect(out.text, contains('SYNTH-VOCAB-Q$i'),
          reason: '第 $i 张不再依赖簇名/二次 get_photo_details 就能读到');
      expect(out.text, contains('--- v$i OCR ---'));
    }
    expect(out.candidateIds!.length, equals(6));
    expect(out.text, isNot(contains('get_photo_details 读全文')),
        reason: '六张总量远低于 6000 字内联预算，不该降级');
  });

  test('v5回放：超 6000 字预算时才降级，溢出 id 带 get_photo_details 提示', () async {
    // 先内联 5000 字，再放 5000 字（必溢出），末尾放 500 字（仍可内联）。
    final specs = [
      ('bigA', 5000, 'SYNTH-OVERFLOW-A'),
      ('bigB', 5000, 'SYNTH-OVERFLOW-B'),
      ('smallC', 500, 'SYNTH-OVERFLOW-C'),
    ];
    for (final (id, len, marker) in specs) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.document,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13),
      ));
      db.ocrMeta.upsert(OcrRow(
        photoId: id,
        text: _synthOcr(len, marker),
        density: 0.5,
        nBlocks: 3,
        status: 'done',
        source: 'synthetic-replay',
      ));
    }

    final out = await queryPhotos({'domain': 'document'}, deps);
    expect(out.text, contains('--- bigA OCR ---'));
    expect(out.text, isNot(contains('--- bigB OCR ---')));
    expect(out.text, contains('bigB ocr:5000字（get_photo_details 读全文）'));
    expect(out.text, contains('--- smallC OCR ---'),
        reason: '预算按条判定：溢出一条之后，小条目仍可内联');
    expect(out.text, contains('SYNTH-OVERFLOW-C'));
  });

  test('v5回放：截图模态 + carrier=doc 的文档截图也内联 OCR', () async {
    db.photoMeta.upsert(PhotoMeta(
      id: 'carrierDoc',
      path: '/tmp/carrierDoc.jpg',
      sha256: 'sha-carrierDoc',
      modality: MediaModality.screenshot,
      carrier: 'doc',
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 11, 17, 10),
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'carrierDoc',
      text: 'SYNTH-CARRIER-DOC-SCREENSHOT-CLAUSE',
      density: 0.8,
      nBlocks: 6,
      status: 'done',
      source: 'synthetic-replay',
    ));

    final out = await queryPhotos({'domain': 'screenshot'}, deps);
    expect(out.text, contains('--- carrierDoc OCR ---'));
    expect(out.text, contains('SYNTH-CARRIER-DOC-SCREENSHOT-CLAUSE'));
  });

  test('v5回放：预算优先文档模态，晚到的 carrier=doc 截图降级为字数提示', () async {
    db.photoMeta.upsert(PhotoMeta(
      id: 'realDoc',
      path: '/tmp/realDoc.jpg',
      sha256: 'sha-realDoc',
      modality: MediaModality.document,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 11, 17, 11),
    ));
    db.photoMeta.upsert(PhotoMeta(
      id: 'lateCarrierDoc',
      path: '/tmp/lateCarrierDoc.jpg',
      sha256: 'sha-lateCarrierDoc',
      modality: MediaModality.screenshot,
      carrier: 'doc',
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 11, 17, 11, 1),
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'realDoc',
      text: _synthOcr(5000, 'SYNTH-PRIORITY-DOC'),
      density: 0.8,
      nBlocks: 10,
      status: 'done',
      source: 'synthetic-replay',
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'lateCarrierDoc',
      text: _synthOcr(5000, 'SYNTH-PRIORITY-CARRIER'),
      density: 0.8,
      nBlocks: 10,
      status: 'done',
      source: 'synthetic-replay',
    ));

    final out = await queryPhotos({}, deps);
    expect(out.text, contains('--- realDoc OCR ---'));
    expect(out.text, contains('SYNTH-PRIORITY-DOC'));
    expect(out.text, isNot(contains('--- lateCarrierDoc OCR ---')));
    expect(out.text, contains('lateCarrierDoc ocr:5000字（get_photo_details 读全文）'));
  });

  /// 检索路径离线夹具：结果/元数据/OCR 全合成，只经 PhotoSearch 接口注入。
  ToolDeps searchDeps(List<String> ids) {
    return ToolDeps(
      db: db,
      search: _ReplaySearch(ids),
    );
  }

  void seedSearchPhoto(String id, {MediaModality modality = MediaModality.photo,
      String? carrier}) {
    db.photoMeta.upsert(PhotoMeta(
      id: id,
      path: '/tmp/$id.jpg',
      sha256: 'sha-$id',
      modality: modality,
      carrier: carrier,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 11, 17, 12),
    ));
  }

  void seedSearchOcr(String id, String text) {
    db.ocrMeta.upsert(OcrRow(
      photoId: id,
      text: text,
      density: 0.8,
      nBlocks: 3,
      status: 'done',
      source: 'synthetic-replay',
    ));
  }

  test('v5回放：search_photos 文档模态候选 OCR 内联', () async {
    seedSearchPhoto('sDoc', modality: MediaModality.document);
    seedSearchOcr('sDoc', 'SYNTH-SEARCH-DOC-FULL-TEXT');
    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(['sDoc']));
    expect(out.text, contains('--- sDoc OCR ---'));
    expect(out.text, contains('SYNTH-SEARCH-DOC-FULL-TEXT'));
  });

  test('v5回放：search_photos 非文档 carrier=doc 候选 OCR 内联', () async {
    seedSearchPhoto('sCarrier', carrier: 'doc');
    seedSearchOcr('sCarrier', 'SYNTH-SEARCH-CARRIER-FULL-TEXT');
    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(['sCarrier']));
    expect(out.text, contains('--- sCarrier OCR ---'));
    expect(out.text, contains('SYNTH-SEARCH-CARRIER-FULL-TEXT'));
  });

  test('v5回放：search_photos 预算溢出时降级为字数提示', () async {
    seedSearchPhoto('sBigA', modality: MediaModality.document);
    seedSearchPhoto('sBigB', modality: MediaModality.document);
    seedSearchOcr('sBigA', _synthOcr(5000, 'SYNTH-SEARCH-OVERFLOW-A'));
    seedSearchOcr('sBigB', _synthOcr(5000, 'SYNTH-SEARCH-OVERFLOW-B'));
    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(['sBigA', 'sBigB']));
    expect(out.text, contains('--- sBigA OCR ---'));
    expect(out.text, isNot(contains('--- sBigB OCR ---')));
    expect(out.text, contains('sBigB ocr:5000字（get_photo_details 读全文）'));
  });

  test('v5回放：search_photos 空态不追加 OCR 段', () async {
    seedSearchPhoto('sEmpty', modality: MediaModality.document);
    seedSearchOcr('sEmpty', 'SYNTH-SEARCH-SHOULD-NOT-APPEAR');
    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const []));
    expect(out.text, '未找到相关照片');
    expect(out.text, isNot(contains('SYNTH-SEARCH-SHOULD-NOT-APPEAR')));
  });

  test('v5回放：search_photos 展示簇活成员数与散图标记', () async {
    seedSearchPhoto('sClusteredA');
    seedSearchPhoto('sClusteredB');
    seedSearchPhoto('sStray');
    db.db.execute(
        'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) '
        "VALUES ('cReplay', 'SYNTH-SEARCH-CLUSTER', 2, X'', 1, 0)");
    for (final id in ['sClusteredA', 'sClusteredB']) {
      db.db.execute(
          'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.1)',
          [id, 'cReplay']);
    }

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'},
        searchDeps(const ['sClusteredA', 'sStray']));
    expect(out.text, contains('SYNTH-SEARCH-CLUSTER(cReplay)·2张'));
    expect(out.text, contains('sStray | 2026-11-17 12:00 | synthetic-replay | 0.90 | 散图'));
  });

  test('v5回放：search_photos 同日未命中文档附内联补充', () async {
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    seedSearchPhoto('sHiddenDoc', modality: MediaModality.document);
    seedSearchPhoto('sHiddenCarrier', carrier: 'doc');
    seedSearchPhoto('sOtherDay', modality: MediaModality.document);
    db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?',
        [DateTime(2026, 11, 16, 9).millisecondsSinceEpoch, 'sOtherDay']);
    seedSearchOcr('sHiddenDoc', 'SYNTH-SAMEDAY-HIDDEN-DOC-OCR');
    seedSearchOcr('sHiddenCarrier', 'SYNTH-SAMEDAY-HIDDEN-CARRIER-OCR');
    seedSearchOcr('sOtherDay', 'SYNTH-SAMEDAY-OTHERDAY-OCR');

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('同日补充：以下 2 张同日文档未入本次检索命中——附内容供判断'));
    expect(out.text, contains('sHiddenDoc |'));
    expect(out.text, contains('sHiddenCarrier | 2026-11-17 12:00 | doc | doc（补充命中） |'));
    expect(out.text, contains('--- sHiddenDoc OCR ---'));
    expect(out.text, contains('SYNTH-SAMEDAY-HIDDEN-DOC-OCR'));
    expect(out.text, contains('--- sHiddenCarrier OCR ---'));
    expect(out.text, contains('SYNTH-SAMEDAY-HIDDEN-CARRIER-OCR'));
    expect(out.text, isNot(contains('sOtherDay |')));
    expect(out.text, isNot(contains('SYNTH-SAMEDAY-OTHERDAY-OCR')));
    expect(out.text, isNot(contains('另有 ')), reason: '未超上限时不带溢出提示');
  });

  test('v5回放：同日文档命中但被显示截断不误计未命中', () async {
    // limit=1：前两张同日文档均被命中，仅首张进入显示窗口。
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    seedSearchPhoto('sTruncatedDoc', modality: MediaModality.document);
    seedSearchPhoto('sTruncatedCarrier', carrier: 'doc');
    // 唯一真正未命中的同日文档。
    seedSearchPhoto('sMissingDoc', modality: MediaModality.document);

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY', 'limit': 1},
        searchDeps(const ['sShownDoc', 'sTruncatedDoc', 'sTruncatedCarrier']));
    expect(out.text, contains('同日补充：以下 1 张同日文档未入本次检索命中——附内容供判断'));
    expect(out.text, contains('sShownDoc |'));
    expect(out.text, isNot(contains('sTruncatedDoc |')));
    expect(out.text, isNot(contains('sTruncatedCarrier |')));
    expect(out.text, contains('sMissingDoc |'));
  });

  test('v5回放：同日文档全命中时不追加补充段', () async {
    seedSearchPhoto('sShownDocA', modality: MediaModality.document);
    seedSearchPhoto('sShownCarrier', carrier: 'doc');
    seedSearchPhoto('sOtherDay', modality: MediaModality.document);
    db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?',
        [DateTime(2026, 11, 16, 9).millisecondsSinceEpoch, 'sOtherDay']);

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'},
        searchDeps(const ['sShownDocA', 'sShownCarrier']));
    expect(out.text, isNot(contains('同日补充：')));
    expect(out.text, isNot(contains('同日文档未在本次命中')));
    expect(out.text, isNot(contains('sOtherDay |')));
  });

  test('v5回放：同日未命中文档超过上限时附真实余数提示', () async {
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    const ids = ['sd1', 'sd2', 'sd3', 'sd4', 'sd5', 'sd6', 'sd7', 'sd8'];
    for (final id in ids) {
      seedSearchPhoto(id, modality: MediaModality.document);
      seedSearchOcr(id, 'SYNTH-SAMEDAY-CAP-$id');
    }

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('同日补充：以下 6 张同日文档未入本次检索命中——附内容供判断'));
    expect(out.text, contains('另有 2 张同日文档未在本次命中——需要完整覆盖时'
        '可用 query_photos 的 domain=document 加时间窗枚举'));
    expect(ids.where((id) => out.text.contains('$id | 2026-11-17 12:00 | document | query（补充命中） |')).length, equals(6));
    expect(ids.where((id) => out.text.contains('--- $id OCR ---')).length, equals(6));
  });

  test('v5回放：同日补充按与已展示文档的时间接近度排序', () async {
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    seedSearchPhoto('sNear', modality: MediaModality.document);
    seedSearchPhoto('sFar', modality: MediaModality.document);
    db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?',
        [DateTime(2026, 11, 17, 11, 59).millisecondsSinceEpoch, 'sNear']);
    db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?',
        [DateTime(2026, 11, 17, 8).millisecondsSinceEpoch, 'sFar']);
    seedSearchOcr('sNear', 'SYNTH-SAMEDAY-NEAR-OCR');
    seedSearchOcr('sFar', 'SYNTH-SAMEDAY-FAR-OCR');
    for (var i = 0; i < 5; i++) {
      final id = 'sCloser$i';
      seedSearchPhoto(id, modality: MediaModality.document);
      db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?',
          [DateTime(2026, 11, 17, 11, 50 + i).millisecondsSinceEpoch, id]);
      seedSearchOcr(id, 'SYNTH-SAMEDAY-CLOSER-$i');
    }
    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('sNear |'), reason: '更近的文档应占最后补充槽');
    expect(out.text, isNot(contains('sFar |')), reason: '更远的文档应被挤出');
  });

  test('v5回放：同日补充 id 不污染任何 ToolOutcome 治理字段', () async {
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    seedSearchPhoto('sHiddenDoc', modality: MediaModality.document);
    seedSearchOcr('sHiddenDoc', 'SYNTH-SAMEDAY-GOV-OCR');

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('sHiddenDoc |'));
    expect(out.candidateIds, equals(['sShownDoc']));
    expect(out.showPhotoIds, equals(['sShownDoc']));
    expect(out.candidateHitCount, equals(1));
    expect(out.candidateCapped, isFalse);
  });

  test('v5回放：同日补充治理字段穷尽——attachPhotoIds/inspectedTextIds 恒空', () async {
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    seedSearchPhoto('sHiddenDoc', modality: MediaModality.document);
    seedSearchOcr('sHiddenDoc', 'SYNTH-SAMEDAY-GOV-EXHAUSTIVE-OCR');

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('sHiddenDoc |'),
        reason: '补充 id 只进 resultText');
    expect(out.candidateIds, equals(['sShownDoc']));
    expect(out.showPhotoIds, equals(['sShownDoc']));
    expect(out.candidateHitCount, equals(1));
    expect(out.candidateCapped, isFalse);
    // 治理字段 items-only：补充 id 与内联 OCR 不得被 loop 误计为附图/已读文本。
    expect(out.attachPhotoIds, isEmpty);
    expect(out.inspectedTextIds, isEmpty);
  });

  test('v5回放：显示窗口无文档行时同日补充门零触发', () async {
    // 库内有同日文档，但显示窗口全是图片；显示文档行的同日关联门必须挡住补充段。
    seedSearchPhoto('sShownImage');
    seedSearchPhoto('sShownImage2');
    seedSearchPhoto('sHiddenDoc', modality: MediaModality.document);
    seedSearchOcr('sHiddenDoc', 'SYNTH-SAMEDAY-NO-DOC-GATE-OCR');

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'},
        searchDeps(const ['sShownImage', 'sShownImage2']));
    expect(out.text, contains('sShownImage |'));
    expect(out.text, contains('sShownImage2 |'));
    expect(out.text, isNot(contains('同日补充：')));
    expect(out.text, isNot(contains('sHiddenDoc |')));
    expect(out.text, isNot(contains('SYNTH-SAMEDAY-NO-DOC-GATE-OCR')));
  });

  test('v5回放：同日补充四层距离全序——近到远严格递增', () async {
    // 4 个候选 < kSameDaySupplementCap(6)，零溢出，故全序在 resultText 内可断言。
    // 以 12:00 为显示文档时间；1/10/60/300 分钟分层；按距离从远到近插入（库序与期望相反）。
    seedSearchPhoto('sShownDoc', modality: MediaModality.document);
    const layers = [
      ('sFar300', 300, 'SYNTH-ORDER-300'),
      ('sFar60', 60, 'SYNTH-ORDER-060'),
      ('sNear10', 10, 'SYNTH-ORDER-010'),
      ('sNear01', 1, 'SYNTH-ORDER-001'),
    ];
    for (final (id, minutes, marker) in layers) {
      seedSearchPhoto(id, modality: MediaModality.document);
      db.db.execute('UPDATE photo_meta SET exif_time = ? WHERE id = ?', [
        DateTime(2026, 11, 17, 12, 0).subtract(Duration(minutes: minutes))
            .millisecondsSinceEpoch,
        id,
      ]);
      seedSearchOcr(id, marker);
    }

    final out = await searchPhotos(
        {'query': 'SYNTH-SEARCH-QUERY'}, searchDeps(const ['sShownDoc']));
    expect(out.text, contains('同日补充：以下 4 张同日文档'),
        reason: '四个候选全部入补充段，零溢出');
    final positions = [for (final (id, _, _) in layers) out.text.indexOf('$id |')];
    expect(positions, everyElement(greaterThan(-1)),
        reason: '四个合成 id 均应出现在补充段');
    for (var i = 1; i < positions.length; i++) {
      expect(positions[i], lessThan(positions[i - 1]),
          reason: '插入序为远→近，输出应为近→远；第 $i 层应早于上一层');
    }
  });

  test('v5回放：3090 字合同 OCR 尾部标记在 2000 之后，get_photo_details 全文返回', () async {
    db.photoMeta.upsert(PhotoMeta(
      id: 'contract',
      path: '/tmp/contract.jpg',
      sha256: 'sha-contract',
      modality: MediaModality.document,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 11, 17, 9),
    ));
    final ocr = 'SYNTH-CONTRACT-PREFIX-' * 90 +
        'X' * (3090 - 90 * 22 - _kTailMarker.length) +
        _kTailMarker;
    expect(ocr.length, equals(3090));
    expect(ocr.indexOf(_kTailMarker), greaterThan(_kOldTruncationPoint),
        reason: '回放旧截断边界：尾部条款必须在 2000 字之后');
    db.ocrMeta.upsert(OcrRow(
      photoId: 'contract',
      text: ocr,
      density: 0.8,
      nBlocks: 10,
      status: 'done',
      source: 'synthetic-replay',
    ));

    final out = await getPhotoDetails({'photo_ids': ['contract']}, deps);
    expect(out.text, contains(ocr));
    expect(out.text, contains(_kTailMarker));
    expect(out.text, isNot(contains('截断')),
        reason: '3090 < kOcrTextCap(100000)，不再触发任何截断行');
    expect(out.inspectedTextIds, contains('contract'));
  });
}

/// 合成检索结果：固定 verdict=ok，无真实检索/网络/用户语料。
class _ReplaySearch implements PhotoSearch {
  const _ReplaySearch(this.ids);
  final List<String> ids;

  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    return SearchResult(
      query: query,
      verdict: ids.isEmpty ? 'no_result' : 'ok',
      items: [
        for (final id in ids)
          SearchItem(photoId: id, score: 0.9, source: 'synthetic-replay'),
      ],
      imagesSent: 0,
      cacheHits: 0,
      tier: 'v21',
      degraded: false,
    );
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
      {String space = 'visual'}) =>
      throw StateError('本测试不应触发图搜图');
}
