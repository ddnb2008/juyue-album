import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/agent_tuning.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('tool_search_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    void add(String id, int? phash, String sha) =>
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: sha,
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: DateTime(2026, 7, 16),
            phash: phash));
    add('p1', 0xFF00FF00FF00FF00, 'sha-a');
    add('p2', 0xFF00FF00FF00FF02, 'sha-a'); // 与 p1 差 2 bit + 同 sha
    add('p3', 0xFF00FF00FF00F00F, 'sha-b'); // 与 p1 差 8 bit（>6 不落 pixel，≤24 命中 burst）
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('search_photos 保序回放适配器结果（包装无扰动）', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [
          SearchItem(photoId: 'p3', score: .9),
          SearchItem(photoId: 'p1', score: .8),
          SearchItem(photoId: 'p2', score: .7),
        ]));
    final out = await searchPhotos({'query': '海边'}, deps);
    final i3 = out.text.indexOf('p3');
    final i1 = out.text.indexOf('p1');
    final i2 = out.text.indexOf('p2');
    expect(i3, greaterThan(-1));
    expect(i3, lessThan(i1));
    expect(i1, lessThan(i2));
    expect(out.text, contains('命中 3'));
  });

  test('search_photos 结果行含相关度分数（2 位小数，agent 判置信度有据）', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [
          SearchItem(photoId: 'p3', score: .9),
          SearchItem(photoId: 'p1', score: .8),
          SearchItem(photoId: 'p2', score: .7),
        ]));
    final out = await searchPhotos({'query': '海边'}, deps);
    expect(out.text, contains('p3 | 2026-07-16 00:00 | v21 | 0.90'));
    expect(out.text, contains('p1 | 2026-07-16 00:00 | v21 | 0.80'));
    expect(out.text, contains('p2 | 2026-07-16 00:00 | v21 | 0.70'));
  });

  test('search_photos score=0 结果行照常输出 0.00（零向量路径不崩）', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.0)]));
    final out = await searchPhotos({'query': 'q'}, deps);
    expect(out.text, contains('p1 | 2026-07-16 00:00 | v21 | 0.00'));
  });

  test('验收 M1/N7：空命中即使 verdict 异常也不冒称命中 0 张', () async {
    final deps = ToolDeps(db: db, search: _FixedSearch(const []));
    final out = await searchPhotos({'query': '空态'}, deps);
    expect(out.text, contains('未找到相关照片'));
    expect(out.text, isNot(contains('命中 0')));
    expect(out.showPhotoIds, isEmpty);
    expect(out.candidateIds, isEmpty);
  });

  test('B1-2：search_photos 空库快退走统一文案，不调底层检索、不报降级', () async {
    var called = 0;
    final emptyDb = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}search-empty.db'));
    addTearDown(emptyDb.close);
    final deps = ToolDeps(db: emptyDb, search: _CountingSearch(() => called++));
    final out = await searchPhotos({'query': '找截图'}, deps);
    expect(called, 0);
    expect(out.text, contains('库内还没有照片，请先到相册页扫描入库或等待扫描完成。'));
    expect(out.candidateIds, isEmpty);
    expect(out.showPhotoIds, isEmpty);
    expect(out.text, isNot(contains('降级')));
  });

  test('B1-2：search_photos 在跑/真没有文案不同，时间窗提示并存', () async {
    final busyDeps = ToolDeps(db: db, search: _FixedSearch(const []))
      ..libraryState = const LibraryStateFact(
          readiness: LibraryReadiness.ingesting, livePhotos: 3);
    final busy = await searchPhotos({'query': '找截图'}, busyDeps);
    expect(busy.text, contains('库内还在入库/识别，当前只查到已落库的照片（3 张）；可稍后再问。'));
    expect(busy.text, contains('未找到相关照片'));
    expect(busy.candidateIds, isEmpty);
    final none = await searchPhotos({'query': '找截图'},
        ToolDeps(db: db, search: _FixedSearch(const [])));
    expect(none.text, isNot(contains('库内还在入库/识别')));
    expect(none.text, contains('未找到相关照片'));
    final windowed = await searchPhotos({
      'query': '找截图',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, busyDeps);
    expect(windowed.text, contains('本次过滤窗：2026-07-01~2026-07-31（含当天）'));
    expect(windowed.text, contains('库内还在入库/识别'));
  });

  test('B1-2：find_duplicates 库空/在跑统一文案，四分支都不跑', () async {
    final emptyDb = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}dup-empty.db'));
    addTearDown(emptyDb.close);
    for (final scope in ['same_image', 'pixel', 'semantic', 'burst']) {
      final empty = await findDuplicates({'scope': scope},
          ToolDeps(db: emptyDb, search: h.noSearch()));
      expect(empty.text, contains('库内还没有照片，请先到相册页扫描入库或等待扫描完成。'));
      expect(empty.text, contains('无法据此判断是否重复。'));
      expect(empty.candidateIds, isEmpty);
      final busy = await findDuplicates({'scope': scope},
          ToolDeps(db: db, search: h.noSearch())
            ..libraryState = const LibraryStateFact(
                readiness: LibraryReadiness.ingesting, livePhotos: 3));
      expect(busy.text, contains('库内还在入库/识别'));
      expect(busy.candidateIds, isEmpty);
    }
  });

  test('search_photos limit≤20 截断', () async {
    final items = List.generate(30,
        (i) => SearchItem(photoId: 'x$i', score: 1 - i / 100));
    final deps = ToolDeps(db: db, search: _FixedSearch(items));
    final out = await searchPhotos({'query': 'q'}, deps);
    expect(out.text, contains('显示前 20'));
    expect(out.text, isNot(contains('x25')));
  });

  // ---- A5（2026-11-15）：search_photos time_start/time_end 时间窗 ----

  PhotoMeta photoAt(String id, DateTime t) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: t,
      );

  test('A5：窗外照片被兜底滤掉+计数行披露（本地档 mock 不滤窗的形态）', () async {
    db.photoMeta.upsert(photoAt('pWin', DateTime(2026, 7, 15)));
    db.photoMeta.upsert(photoAt('pOut', DateTime(2026, 8, 20)));
    // 窗外照片余弦更高且排前（模拟本地档 runner 无窗检索的原始序）
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [
          SearchItem(photoId: 'pOut', score: 0.95),
          SearchItem(photoId: 'pWin', score: 0.80),
        ]));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, deps);
    expect(out.text, contains('时间窗内命中 1 张（窗外 1 张候选）'));
    expect(out.text, contains('pWin | 2026-07-15'));
    expect(out.text.contains('pOut | '), isFalse);
    expect(out.candidateIds, ['pWin']);
    expect(out.showPhotoIds, ['pWin']);
  });

  test('A5：time_end 含当天（te+1 天语义，与 query_photos 同款）', () async {
    db.photoMeta.upsert(photoAt('pD1', DateTime(2026, 7, 16, 15, 30)));
    db.photoMeta.upsert(photoAt('pD2', DateTime(2026, 7, 17, 8, 0)));
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [
          SearchItem(photoId: 'pD1', score: 0.9),
          SearchItem(photoId: 'pD2', score: 0.8),
        ]));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-16',
      'time_end': '2026-07-16',
    }, deps);
    expect(out.text, contains('pD1'));
    expect(out.text.contains('pD2 | '), isFalse);
    expect(out.text, contains('窗外 1 张候选'));
  });

  test('A5：空窗态带窗外候选数，模型可放宽重试', () async {
    db.photoMeta.upsert(photoAt('pOut', DateTime(2026, 8, 20)));
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'pOut', score: 0.9)]));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, deps);
    expect(out.text, contains('时间窗内未找到相关照片（窗外 1 张候选）'));
    expect(out.text, contains('可放宽时间范围'));
    expect(out.candidateIds, isEmpty);
    expect(out.showPhotoIds, isEmpty);
  });

  test('B1-8：空库快退提前返回也带日期丢弃标记', () async {
    final emptyDb = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}search-date-empty.db'));
    addTearDown(emptyDb.close);
    final deps = ToolDeps(db: emptyDb, search: h.noSearch());
    final out =
        await searchPhotos({'query': 'x', 'time_start': '2026-02-30'}, deps);
    expect(out.text, contains('库内还没有照片'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('B1-8：零结果带窗提前返回也带日期丢弃标记', () async {
    // time_start 认不出 → 无参数窗；_FixedSearch 空结果走无窗零结果早退。
    final deps = ToolDeps(db: db, search: _FixedSearch(const []));
    final out = await searchPhotos({
      'query': 'x',
      'time_start': '2026-02-30',
      'time_end': '2026-12-31',
    }, deps);
    expect(out.text, contains('未找到相关照片'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('B1-8：零结果无窗提前返回也带日期丢弃标记', () async {
    final deps = ToolDeps(db: db, search: _FixedSearch(const []));
    final out = await searchPhotos({
      'query': 'x',
      'time_start': '2026-02-30',
    }, deps);
    expect(out.text, contains('未找到相关照片'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('A5：窗滤零丢弃的空态不归因时间窗（复审 MINOR-2）', () async {
    // 链路原生零候选（windowDropped=0，无 items 可滤 → outWin=0）：
    // 不再报「窗外 0 张候选」误导模型放宽窗宽。
    db.photoMeta.upsert(photoAt('pIn', DateTime(2026, 7, 15)));
    final deps = ToolDeps(db: db, search: _FixedSearch(const []));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, deps);
    expect(out.text,
        contains('未找到相关照片（时间窗未过滤任何候选，未命中与时间窗无关）'));
    expect(out.text, isNot(contains('窗外 0 张候选')));
    expect(out.text, isNot(contains('放宽时间范围')));
    expect(out.candidateIds, isEmpty);
  });

  test('A5：schema 窗转发走 extraTimeWindows 通道（生产通道钉死）', () async {
    final cap = _CaptureSearch();
    // te+1 天含当天：end=2026-08-01 00:00
    await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, ToolDeps(db: db, search: cap));
    expect(cap.last, isNotNull);
    expect(cap.last!.length, 1);
    expect(cap.last!.first.start, DateTime(2026, 7, 1));
    expect(cap.last!.first.end, DateTime(2026, 8, 1));
    // 只给 time_start：开区间哨兵
    await searchPhotos(
        {'query': '海边', 'time_start': '2026-07-01'},
        ToolDeps(db: db, search: cap));
    expect(cap.last!.first.start, DateTime(2026, 7, 1));
    expect(cap.last!.first.end, DateTime(2100, 12, 31));
  });

  test('A5：双通道验证行——文本时间词与参数窗并存时回验证行', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out = await searchPhotos({
      'query': '2026年1月的海边',
      'time_start': '2026-06-01',
      'time_end': '2026-06-30',
    }, deps);
    expect(out.text, contains('注意：查询文本时间词与 time_start/time_end 同时生效'));
    expect(out.text, contains('文本窗=2026 年1 月 2026-01-01~2026-01-31'));
    expect(out.text, contains('参数窗=指定时间窗 2026-06-01~2026-07-01'));
  });

  test('A5：畸形日期回显（#71 同款），窗不生效不误滤', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out =
        await searchPhotos({'query': '海边', 'time_start': '2026-02-30'}, deps);
    expect(out.text, contains('注意：日期参数 time_start 无法识别'));
    expect(out.text, contains('命中 1 张')); // 无窗口径（非时间窗内口径）
    expect(out.dateFilterDropped, isTrue);
  });

  test('A5：云档 windowDropped 透传进计数行（出口窗滤的窗外候选）', () async {
    final deps = ToolDeps(
        db: db,
        search: _WindowedMock(const [
          SearchItem(photoId: 'p1', score: 0.9),
          SearchItem(photoId: 'p2', score: 0.8),
        ], windowDropped: 3));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, deps);
    // p1/p2 均为 setUp 种的 2026-07-16（窗内），工具层兜底滤零丢弃，
    // 窗外 3 张来自出口 postProcessV21 差值。
    expect(out.text, contains('时间窗内命中 2 张（窗外 3 张候选）'));
  });

  // T4：search_photos 参数时间窗回显
  test('T4：search_photos 参数窗回显——仅参数窗时显示过滤窗', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out = await searchPhotos({
      'query': '海边',
      'time_start': '2026-07-01',
      'time_end': '2026-07-31',
    }, deps);
    // 仅参数窗（无文本时间词）：显示过滤窗回显行
    expect(out.text, contains('本次过滤窗：2026-07-01~2026-07-31（含当天）'));
    expect(out.text, isNot(contains('照片日期')));
    expect(out.dateFilterDropped, isFalse);
  });

  test('T4：search_photos 双窗并存时不重复回显参数窗', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out = await searchPhotos({
      'query': '2026年1月的海边',
      'time_start': '2026-06-01',
      'time_end': '2026-06-30',
    }, deps);
    // 双窗并存：验证行已含参数窗描述，不重复显示「本次过滤窗」
    expect(out.text, contains('注意：查询文本时间词与 time_start/time_end 同时生效'));
    expect(out.text, contains('参数窗=指定时间窗 2026-06-01~2026-07-01'));
    expect(out.text, isNot(contains('本次过滤窗：')));
  });

  test('T4：search_photos 畸形日期无回显行——droppedDates 单独报', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out = await searchPhotos({'query': '海边', 'time_start': '2026-02-30'}, deps);
    // 畸形日期：无过滤窗回显行（避免与 droppedDates 重复报错）
    expect(out.text, isNot(contains('本次过滤窗')));
    // droppedDates 仍按 #71 报告
    expect(out.text, contains('注意：日期参数 time_start 无法识别'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('T4：search_photos 无时间参数无回显行', () async {
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p1', score: 0.9)]));
    final out = await searchPhotos({'query': '海边'}, deps);
    expect(out.text, isNot(contains('本次过滤窗')));
  });

  test('same_image：同 sha256 成组', () async {
    final deps = ToolDeps(db: db, search: h.noSearch());
    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, contains('p2'));
    expect(out.text, isNot(contains('p3')));
  });

  test('pixel：phash 差 2 bit 命中同组', () async {
    final deps = ToolDeps(db: db, search: h.noSearch());
    final out = await findDuplicates({'scope': 'pixel'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, contains('保留'));
  });

  test('pixel：隐式参照收窄后提示组数与展示组数一致（旧形状报 2 组）', () async {
    // p1/p2 pHash 差 2 bit 成组；p4/p5 差 2 bit 成另一组且与 p1 组相距 >6 bit。
    const p4 = 0xF000F000F000F000;
    const p5 = 0xF000F000F000F002;
    void add(String id, int phash) => db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          phash: phash,
        ));
    add('p4', p4);
    add('p5', p5);

    final all = await findDuplicates({'scope': 'pixel'}, ToolDeps(db: db, search: h.noSearch()));
    expect(all.text, contains('近重复（pHash≤6 ∪ dHash≤4）：2 组'));
    expect(all.text, contains('发现 2 组重复'));

    final deps = ToolDeps(db: db, search: h.noSearch());
    deps.implicitPhotoId = 'p4';
    final narrowed = await findDuplicates({'scope': 'pixel'}, deps);
    expect(narrowed.text, contains('近重复（pHash≤6 ∪ dHash≤4）：1 组'));
    expect(narrowed.text, contains('发现 1 组重复'));
    expect(narrowed.text, isNot(contains('发现 2 组重复')));
    expect(narrowed.candidateIds, ['p4', 'p5']);
  });

  test('semantic：隐式参照收窄后提示组数与展示组数一致（旧形状报 2 组）', () async {
    Float32List vec(double b) {
      final v = Float32List(4);
      v[0] = 1;
      v[1] = b;
      return v;
    }
    void add(String id) => db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
    for (final id in ['p6', 'p7', 'p8', 'p9']) {
      add(id);
    }
    db.visualVec.upsert('p6', vec(0));
    db.visualVec.upsert('p7', vec(0.1)); // cos≈0.995 同组
    db.visualVec.upsert('p8', vec(10));
    db.visualVec.upsert('p9', vec(10.1)); // 另一组，与 p6/p7 cos≈0.1

    final all = await findDuplicates({'scope': 'semantic'}, ToolDeps(
        db: db, search: h.noSearch()));
    expect(all.text, contains('语义相似（cos≥0.94）：2 组'));
    expect(all.text, contains('发现 2 组重复'));

    final deps = ToolDeps(db: db, search: h.noSearch());
    deps.implicitPhotoId = 'p8';
    final narrowed = await findDuplicates({'scope': 'semantic'}, deps);
    expect(narrowed.text, contains('语义相似（cos≥0.94）：1 组'));
    expect(narrowed.text, contains('发现 1 组重复'));
    expect(narrowed.text, isNot(contains('发现 2 组重复')));
    expect(narrowed.candidateIds, ['p8', 'p9']);
  });

  test('burst：pHash≤24 连拍带把 p1/p3 也编进一组', () async {
    final deps = ToolDeps(db: db, search: h.noSearch());
    final out = await findDuplicates({'scope': 'burst'}, deps);
    expect(out.text, contains('p3'));
  });

  test('B1-6：主 key 未变仅 dedup_merge 变化，查重报告复用并标 stale 且保留行动提示', () async {
    final deps = ToolDeps(db: db, search: h.noSearch());
    final first = await findDuplicates({'scope': 'pixel'}, deps);
    expect(first.text, contains('发现 '));
    expect(first.text, isNot(contains('正在入库/识别，查重结果是当前快照')));
    // 成员关系重算（全清后按 now 重写），行数/最大 id/向量数不变。
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: 'p1', keepId: 'p2', stage: 's1'),
    ]);
    final stale = await findDuplicates({'scope': 'pixel'}, deps);
    expect(stale.text,
        contains('正在入库/识别，查重结果是当前快照，可能变化；发现 '));
    expect(stale.text, contains('可直接调用 propose_cleanup 出确认卡征询'));
  });

  test('B1-6：在跑态查重统一快退（B1-2 在前），快照句由 cleanupActionHint 单元锁住', () async {
    final busy = ToolDeps(db: db, search: h.noSearch())
      ..libraryState = const LibraryStateFact(
          readiness: LibraryReadiness.ingesting, livePhotos: 3);
    final out = await findDuplicates({'scope': 'semantic'}, busy);
    // B1-2 的 in-progress 快退先于四分支——工具层零候选、零快照句。
    expect(out.text, contains('库内还在入库/识别'));
    expect(out.candidateIds, isEmpty);
    // 快照句与行动提示并存的实现锁：pixel/semantic 分支在稳定态之外
    // 经 cleanupActionHint 注入；本单元锁证明任何状态都不吞行动提示。
    expect(cleanupActionHint(2, ingesting: true),
        '正在入库/识别，查重结果是当前快照，可能变化；'
        '发现 2 组重复；如用户意图涉及清理，可直接调用 propose_cleanup 出确认卡征询');
    expect(cleanupActionHint(2, stale: true),
        '正在入库/识别，查重结果是当前快照，可能变化；'
        '发现 2 组重复；如用户意图涉及清理，可直接调用 propose_cleanup 出确认卡征询');
    expect(cleanupActionHint(2),
        '发现 2 组重复；如用户意图涉及清理，可直接调用 propose_cleanup 出确认卡征询');
  });

  test('未知 scope 报校验错误（模型自纠）', () async {
    final deps = ToolDeps(db: db, search: h.noSearch());
    final out = await findDuplicates({'scope': 'x'}, deps);
    expect(out.text, contains('校验错误'));
  });

  test('burst 超 5000 张照常出组：滑窗配对取代全库两两比，张数硬帽已删（K1）', () async {
    // 5001 张同 pHash、拍摄时间逐秒递增：相邻 10 秒内首尾相连成一组。
    // setUp 的 p1/p2/p3 同秒、pHash 距 ≤8，另成一组。
    for (var i = 0; i < 5001; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'b$i',
          path: '/tmp/b$i.jpg',
          sha256: 'sha-$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16).add(Duration(seconds: i)),
          phash: 1));
    }
    final deps = ToolDeps(db: db, search: h.noSearch());
    final out = await findDuplicates({'scope': 'burst'}, deps);
    expect(out.text, isNot(contains('校验错误')));
    expect(out.text, contains('连拍带（pHash≤8 且间隔≤10秒）：2 组'));
    expect(out.text, contains('（5001张）'));
    expect(out.candidateIds, hasLength(5004));
    expect(out.proposal, isNull);
  });

  test('burstPairs：小夹具与旧全配对的参照对逐对一致（参照对手写）', () {
    // 时间轴（相对 T 的秒）/pHash：a=0/0、b=8/1、c=9/0x3FE、d=21/0、e=22/1、f=10/0x7F。
    // 旧双循环给出的对（手写）：a-b（隔 8 秒、距 1）、a-f（恰隔 10 秒、距 7，
    // 边界含）、b-f（隔 2 秒、距 6）、c-f（隔 1 秒、距 4）、d-e（隔 1 秒、距 1）。
    // 被海明距挡掉：a-c（距 9）、b-c（距 10）。被 10 秒窗挡掉：a-d/b-d/c-d
    // （pHash 相近但隔 ≥12 秒）、a-e/b-e/d-f/e-f。
    final t = DateTime(2026, 7, 16);
    PhotoMeta p(String id, int sec, int phash) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: t.add(Duration(seconds: sec)),
        phash: phash);
    final a = p('a', 0, 0),
        b = p('b', 8, 1),
        c = p('c', 9, 0x3FE),
        d = p('d', 21, 0),
        e = p('e', 22, 1),
        f = p('f', 10, 0x7F);
    // 乱序入参：函数内部按拍摄时间排。
    final pairs = burstPairs([d, c, a, e, b, f]);
    expect(
        {for (final (x, y) in pairs) (x, y)},
        {(a.id, b.id), (a.id, f.id), (b.id, f.id), (c.id, f.id), (d.id, e.id)});
  });

  test('burst：无拍摄时间的照片不参与配对，回执披露跳过张数（K1）', () async {
    // pHash 取与 setUp 的 p1/p2/p3 都相距很远的值，避免夹具间串组。
    PhotoMeta p(String id, DateTime? t) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: t,
        phash: 0x0F0F0F0F0F0F0F0F);
    db.photoMeta.upsert(p('t1', DateTime(2026, 7, 16)));
    db.photoMeta.upsert(p('t2', DateTime(2026, 7, 16).add(Duration(seconds: 2))));
    db.photoMeta.upsert(p('t3', null)); // 无拍摄时间：同 pHash 也不配
    final out = await findDuplicates(
        {'scope': 'burst'}, ToolDeps(db: db, search: h.noSearch()));
    // setUp 的 p1/p2/p3 同秒、pHash 距 ≤8，另成一组。
    expect(out.text, contains('连拍带（pHash≤8 且间隔≤10秒）：2 组'));
    expect(out.candidateIds!.toSet(), {'p1', 'p2', 'p3', 't1', 't2'});
    expect(out.text, contains('1 张照片没有拍摄时间，未参与连拍配对'));
    expect(out.text, isNot(contains('t3')));
  });

  test('K1：find_duplicates 定义带 75 秒单独超时，其余工具不带，且不出 wire', () {
    final defs = searchAndDupToolsForMode(ActiveMode.cloud);
    final dup = defs.firstWhere((d) => d.name == 'find_duplicates');
    expect(dup.timeout, AgentTuning.dedupToolTimeout);
    expect(dup.timeout, const Duration(seconds: 75));
    expect(defs.firstWhere((d) => d.name == 'search_photos').timeout, isNull);
    // 模型侧 tools 形状不变：超时是客户端执行参数，不进 wire。
    expect(dup.toWire().keys, ['type', 'function']);
    expect((dup.toWire()['function'] as Map).keys, ['name', 'description', 'parameters']);
  });

  test('fmtGroups：组号序号 + keep 序号指向 g.keep 而非组首', () {
    final out = fmtGroups('测试', [
      ['a', 'b', 'c']
    ], keep: {'a': 'b'});
    // 序号与 id 空格分隔：贴连时 GLM 会把零串多数一位（真机 10-05）。
    expect(out, contains('组1（3张）：① a  ② b  ③ c'));
    expect(out, contains('保留②（清晰度最高）'));
    expect(out, isNot(contains('保留①')));
  });

  test('fmtGroups 展示上限单一源：成员截断与省略号同随 dedupGroupCap（U15）', () {
    final ids = [for (var i = 0; i < AppConfig.dedupGroupCap + 2; i++) 'id$i'];
    final out = fmtGroups('测试', [ids]);
    // 展示恰好上限个成员，第 cap+1 个不出现；超限时给省略号。
    expect(out, contains('① id0'));
    expect(out, contains(ids[AppConfig.dedupGroupCap - 1]));
    expect(out, isNot(contains(ids[AppConfig.dedupGroupCap])));
    expect(out, contains('（${ids.length}张）'));
    expect(out, contains(' …'));

    final exact = fmtGroups('测试', [ids.sublist(0, AppConfig.dedupGroupCap)]);
    expect(exact, isNot(contains(' …')));
  });

  test('burst scope 仅 phash 非空照片（P0-1 回归锁）', () async {
    // 构造病态库：6000 张照片，仅 10 张有 phash
    for (var i = 0; i < 6000; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'burst_$i',
          path: '/tmp/burst_$i.jpg',
          sha256: 'sha-burst-$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          phash: i < 10 ? 0xFF00FF00FF00FF00 : null));
    }
    final deps = ToolDeps(db: db, search: h.noSearch());
    // 有 pHash 的只有 10 张：配对只在这 10 张里做，不该被 6000 张拖慢
    final sw = Stopwatch()..start();
    final out = await findDuplicates({'scope': 'burst'}, deps);
    sw.stop();
    expect(out.text, isNot(contains('校验错误')));
    expect(sw.elapsedMilliseconds, lessThan(2000), // 宽松上限：O(10²) 瞬时，6000² 会超时
        reason: '若遍历 6000 张会在 CI 环境明显超时');
  });
  test('find_duplicates 隐式参照：只保留含参照图的重复组（无参照行为不变）', () async {
    final deps = ToolDeps(db: db, search: _FixedSearch(const []));
    // p1/p2 同 sha 成一组；无参照时输出该组。
    final all = await findDuplicates({'scope': 'same_image'}, deps);
    expect(all.text, contains('内容相同（sha256）：1 组'));

    // 有隐式参照且参照不在组里（p3 sha-b 独一张）→ 无组。
    deps.implicitPhotoId = 'p3';
    final narrowed = await findDuplicates({'scope': 'same_image'}, deps);
    expect(narrowed.text, contains('内容相同（sha256）：无组'));

    // 参照在组里（p1）→ 保留该组。
    deps.implicitPhotoId = 'p1';
    final kept = await findDuplicates({'scope': 'same_image'}, deps);
    expect(kept.text, contains('内容相同（sha256）：1 组'));
  });

  test('B3-9：本地档 def handler 传档位，传 mode 时回执标注未生效；不传不标', () async {
    for (var i = 0; i < 3; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i', path: '/tmp/p$i.jpg', sha256: 's-$i',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    final localDef = searchAndDupToolsForMode(ActiveMode.local)
        .firstWhere((d) => d.name == 'search_photos');
    final cloudDef = searchAndDupToolsForMode(ActiveMode.cloud)
        .firstWhere((d) => d.name == 'search_photos');
    final deps = ToolDeps(db: db, search: _FixedSearch(const [
      SearchItem(photoId: 'p0', score: .9),
      SearchItem(photoId: 'p1', score: .8),
    ]));
    final localWithMode = await localDef.handler({'query': 'q', 'mode': 'text'}, deps);
    expect(localWithMode.text, startsWith('（本地档：mode 未生效）'));
    final localNoMode = await localDef.handler({'query': 'q'}, deps);
    expect(localNoMode.text, isNot(contains('本地档：mode 未生效')));
    final cloudWithMode = await cloudDef.handler({'query': 'q', 'mode': 'text'}, deps);
    expect(cloudWithMode.text, isNot(contains('本地档：mode 未生效')));
    // 本地档 handler 仍照常返回检索结果（note 只是前缀，零行为变化）。
    expect(localWithMode.text, contains('p0 |'));
  });

  test('P8：search_photos 回执带本地档说明行（r.mode==local）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0', path: '/tmp/p0.jpg', sha256: 's-0',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    final def = searchAndDupToolsForMode(ActiveMode.local)
        .firstWhere((d) => d.name == 'search_photos');
    final deps = ToolDeps(
        db: db,
        search: _FixedSearch(const [SearchItem(photoId: 'p0', score: .9)],
            mode: 'local'));
    final out = await def.handler({'query': 'q'}, deps);
    expect(out.text, contains('本地档：以下是设备上算出的最相似 24 张'));
    expect(out.text, contains('p0 |'));
  });

  test('P8：云端档回执无本地档说明行', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0', path: '/tmp/p0.jpg', sha256: 's-0',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    final def = searchAndDupToolsForMode(ActiveMode.cloud)
        .firstWhere((d) => d.name == 'search_photos');
    final deps = ToolDeps(
        db: db, search: _FixedSearch(const [SearchItem(photoId: 'p0', score: .9)]));
    final out = await def.handler({'query': 'q'}, deps);
    expect(out.text, contains('p0 |'));
    expect(out.text, isNot(contains('本地档：以下是')));
  });

}

/// B1-2：验证空库快退零检索调用。
class _CountingSearch implements PhotoSearch {
  const _CountingSearch(this.onCall);
  final void Function() onCall;
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    onCall();
    return const SearchResult(
      query: '', verdict: 'ok', items: [], imagesSent: 0,
      cacheHits: 0, tier: 'unit', degraded: false);
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}

/// A5：捕获 extraTimeWindows 的假检索（通道转发断言用）。
class _CaptureSearch implements PhotoSearch {
  List<TimeWindow>? last;
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    last = extraTimeWindows;
    return SearchResult(
      query: query,
      verdict: 'ok',
      items: const [SearchItem(photoId: 'p1', score: 0.9)],
      imagesSent: 0,
      cacheHits: 0,
      tier: 'unit',
      degraded: false,
    );
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}

/// A5：模拟云档出口——窗滤已在链内完成（windowDropped 已带差值），
/// 工具层兜底滤应为 no-op。
class _WindowedMock implements PhotoSearch {
  const _WindowedMock(this.items, {required this.windowDropped});
  final List<SearchItem> items;
  final int windowDropped;
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    expect(extraTimeWindows, isNotNull,
        reason: '云档形态下 schema 窗必须已走 SearchService 通道');
    return SearchResult(
      query: query,
      verdict: 'ok',
      items: items,
      imagesSent: 0,
      cacheHits: 0,
      tier: 'unit',
      degraded: false,
      windowDropped: windowDropped,
    );
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}

class _FixedSearch implements PhotoSearch {
  const _FixedSearch(this.items, {this.mode = 'v21'});
  final List<SearchItem> items;
  final String mode; // P8：本地档说明行按 r.mode 判
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      SearchResult(
        query: query,
        verdict: 'yes',
        items: items,
        imagesSent: 0,
        cacheHits: 0,
        tier: 'unit',
        degraded: false,
        mode: mode,
      );

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}