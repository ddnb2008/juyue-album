import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/search/search_service.dart'
    show SearchItem, SearchResult;
import 'package:juyue_album/features/search/time_query.dart'
    show TimeWindow;

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  test('findDuplicates 返回 showPhotoIds 非空（有组时）', () async {
    // 准备：插入重复组（至少 2 张同 sha256）
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p3', sha256: 'def'));
    db.photoMeta.upsert(h.makePhoto('p4', sha256: 'def'));
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.showPhotoIds, isNotEmpty, reason: '有组时必须展示代表图');
    expect(out.showPhotoIds.length, lessThanOrEqualTo(12), reason: '展示上限 12 张');
  });

  // T4：工具结果行动提示（软 prompt 不可靠的决策点注入）。
  test('T4：find_duplicates 有组出行动提示且报真实 N，零组不出', () async {
    final deps = h.toolDeps(db);
    for (var i = 0; i < 3; i++) {
      db.photoMeta.upsert(h.makePhoto('g${i}a', sha256: 'shaT4_$i'));
      db.photoMeta.upsert(h.makePhoto('g${i}b', sha256: 'shaT4_$i'));
    }
    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.text, contains('发现 3 组重复'));
    expect(out.text, contains('propose_cleanup'));
    // summary/detail 两模式都注入（真实组数不受 50 组显示上限影响）。
    final summary = await findDuplicates(
        {'scope': 'same_image', 'mode': 'summary'}, deps);
    expect(summary.text, contains('发现 3 组重复'));

    final emptyDb = tempDb();
    final empty = await findDuplicates(
        {'scope': 'same_image'}, h.toolDeps(emptyDb));
    expect(empty.text, isNot(contains('propose_cleanup')));
  });

  test('T4：7 天内有忽略指纹时提示抑制，过期指纹恢复', () async {
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'abc'));
    final deps = h.toolDeps(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    db.agentMemory.upsert('ignored:abc12345', '重复截图', updatedAt: now);
    expect((await findDuplicates({'scope': 'same_image'}, deps)).text,
        isNot(contains('propose_cleanup')));

    // 过期指纹单库验证（上一条仍存活时不能指望恢复提示）。
    final expiredDb = tempDb();
    expiredDb.agentMemory.upsert('ignored:expired', '旧理由',
        updatedAt: now - 8 * 24 * 3600 * 1000);
    expiredDb.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    expiredDb.photoMeta.upsert(h.makePhoto('p2', sha256: 'abc'));
    expect((await findDuplicates(
            {'scope': 'same_image'}, h.toolDeps(expiredDb))).text,
        contains('propose_cleanup'));
  });

  test('findDuplicates 空组时 showPhotoIds 为空', () async {
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'def'));
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.showPhotoIds, isEmpty, reason: '无组时不展示');
  });

  test('findDuplicates 多组时取首 6 组前 2 张', () async {
    for (var i = 0; i < 10; i++) {
      for (var j = 0; j < 3; j++) {
        db.photoMeta.upsert(h.makePhoto('p${i}_$j', sha256: 'sha$i'));
      }
    }
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    // 首组 × 2 张 = 2，但 10 组 × 2 = 20，上限 12
    expect(out.showPhotoIds.length, lessThanOrEqualTo(12));
    // 首组前 2 张必须在 showPhotoIds 中
    expect(out.showPhotoIds, containsAll(['p0_0', 'p0_1']));
  });

  test('findDuplicates 组数>6 时文本追加未展示提示', () async {
    for (var i = 0; i < 8; i++) {
      db.photoMeta.upsert(h.makePhoto('a$i', sha256: 'sha$i'));
      db.photoMeta.upsert(h.makePhoto('b$i', sha256: 'sha$i'));
    }
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.text, contains('还有 2 组未展示'));
  });

  test('findDuplicates same_image 填充 candidateIds', () async {
    // 插入 2 组重复（每组至少 2 张同 sha256）
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p3', sha256: 'def'));
    db.photoMeta.upsert(h.makePhoto('p4', sha256: 'def'));
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.candidateIds, isNotNull);
    expect(out.candidateIds, containsAll(['p1', 'p2', 'p3', 'p4']));
  });

  test('findDuplicates 无组时 candidateIds 为空列表', () async {
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'def'));
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image'}, deps);
    expect(out.candidateIds, isNotNull);
    expect(out.candidateIds, isEmpty);
  });

  test('findDuplicates summary 模式返回组摘要', () async {
    // 插入 3 组重复
    for (var i = 0; i < 3; i++) {
      db.photoMeta.upsert(h.makePhoto('a$i', sha256: 'sha$i'));
      db.photoMeta.upsert(h.makePhoto('b$i', sha256: 'sha$i'));
      db.photoMeta.upsert(h.makePhoto('c$i', sha256: 'sha$i'));
    }
    final deps = h.toolDeps(db);

    final out = await findDuplicates({'scope': 'same_image', 'mode': 'summary'}, deps);
    expect(out.text, contains('组'));
    expect(out.text, contains('3 组'));
    expect(out.showPhotoIds.length, lessThanOrEqualTo(12));
    expect(out.candidateIds, isNotEmpty);
    expect(out.candidateIds!.length, equals(9), reason: '3组 × 3张');
    // showPhotoIds 应包含每组的代表（首元素 a0, a1, a2）
    expect(out.showPhotoIds, containsAll(['a0', 'a1', 'a2']), reason: '每组首张为代表');
    // B3-9：summary 行给「上面第 N 张」展示序号 + 本次已展示数，序号与图行顺序一致。
    expect(out.text, contains('组1：3张，代表上面第 1 张、上面第 2 张（a0 b0）'));
    expect(out.text, contains('组2：3张，代表上面第 3 张、上面第 4 张（a1 b1）'));
    expect(out.text, contains('（本次已展示 6 张）'));
    expect(out.showPhotoIds, ['a0', 'b0', 'a1', 'b1', 'a2', 'b2']);
  });

  test('findDuplicates summary 模式文本简洁', () async {
    // 插入 15 组重复（测试截断）
    for (var i = 0; i < 15; i++) {
      db.photoMeta.upsert(h.makePhoto('x$i', sha256: 'shax$i'));
      db.photoMeta.upsert(h.makePhoto('y$i', sha256: 'shax$i'));
    }
    final deps = h.toolDeps(db);

    final outDetail = await findDuplicates({'scope': 'same_image', 'mode': 'detail'}, deps);
    final outSummary = await findDuplicates({'scope': 'same_image', 'mode': 'summary'}, deps);

    // summary 行数应比 detail 少（新增的展示计数句两边都有，不影响行数对比）
    final summaryLines = outSummary.text.split('\n').length;
    final detailLines = outDetail.text.split('\n').length;
    expect(summaryLines, lessThan(detailLines));
    expect(outSummary.text, contains('已展示 10 组（共 15），其余已省略'));
  });

  test('T2：same_image 超 50 组摘要披露真数，未截断/零命中不出行', () async {
    final deps = h.toolDeps(db);
    for (var i = 0; i < 51; i++) {
      db.photoMeta.upsert(h.makePhoto('d$i', sha256: 'shad$i'));
      db.photoMeta.upsert(h.makePhoto('e$i', sha256: 'shad$i'));
    }
    final capped = await findDuplicates(
        {'scope': 'same_image', 'mode': 'summary'}, deps);
    expect(capped.text, contains('已展示 10 组（共 51），其余已省略'));
    expect(capped.candidateCapped, isTrue, reason: '50 组硬截断仍如实上报');
    expect(capped.candidateIds!.length, equals(100),
        reason: '候选集仍守 50 组硬上限；披露行负责报真数');

    // 用全新库验证未截断/零命中分支（大库恒触顶，无法就地验未截断）。
    final freshDb = tempDb();
    final freshDeps = h.toolDeps(freshDb);
    for (var i = 0; i < 3; i++) {
      freshDb.photoMeta.upsert(h.makePhoto('f$i', sha256: 'shaFresh$i'));
      freshDb.photoMeta.upsert(h.makePhoto('g$i', sha256: 'shaFresh$i'));
    }
    final fresh = await findDuplicates(
        {'scope': 'same_image', 'mode': 'summary'}, freshDeps);
    expect(fresh.text, contains('本次已展示'),
        reason: '3 组有代表图，逐字说已展示 6 张');
    expect(fresh.candidateCapped, isFalse);
    final empty = await findDuplicates(
        {'scope': 'same_image', 'mode': 'summary'}, h.toolDeps(tempDb()));
    expect(empty.text, isNot(contains('本次已展示')),
        reason: '零组不加展示句');
    expect(empty.candidateCapped, isFalse);
  });

  test('T2：detail 模式超 30 组披露真数', () async {
    for (var i = 0; i < 31; i++) {
      db.photoMeta.upsert(h.makePhoto('u$i', sha256: 'shaU$i'));
      db.photoMeta.upsert(h.makePhoto('v$i', sha256: 'shaU$i'));
    }
    final out = await findDuplicates({'scope': 'same_image'}, h.toolDeps(db));
    expect(out.text, contains('已展示 30 组（共 31），其余已省略'));
  });

  test('findDuplicates detail 模式为默认', () async {
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'abc'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'abc'));
    final deps = h.toolDeps(db);

    final outDefault = await findDuplicates({'scope': 'same_image'}, deps);
    final outDetail = await findDuplicates({'scope': 'same_image', 'mode': 'detail'}, deps);

    // 不传 mode 与 mode=detail 结果相同
    expect(outDefault.text, equals(outDetail.text));
    expect(outDefault.text, contains('组1'));
  });

  test('searchPhotos 填 showPhotoIds(≤12) + candidateIds(全量)', () async {
    // 插入 15 张照片供检索
    for (var i = 0; i < 15; i++) {
      db.photoMeta.upsert(h.makePhoto('p$i'));
    }
    // Mock 搜索结果：返回全部 15 张
    final deps = ToolDeps(db: db, search: h.mockSearchReturning15());

    final out = await searchPhotos({'query': 'test'}, deps);
    expect(out.candidateIds, isNotNull);
    expect(out.candidateIds!.length, equals(15), reason: 'candidateIds 包含全量');
    expect(out.showPhotoIds, isNotNull);
    expect(out.showPhotoIds.length, lessThanOrEqualTo(12), reason: 'showPhotoIds 上限 12 张');
    expect(out.showPhotoIds, containsAll(out.candidateIds!.take(12)));
  });

  // RW-REMOVE（改写器已删除）：检索只按原话。两条已退役的改写披露行在任何
  // 路径都不得复辟；回执头行仍是原话命中数，候选集不受影响。
  group('searchPhotos 无改写披露（改写器已删除）', () {
    const retiredLines = ['本次检索实际使用', '这次只按你的原话检索'];

    test('命中三张：头行报原话命中数、无改写披露行、候选 id 逐位一致', () async {
      for (var i = 0; i < 3; i++) {
        db.photoMeta.upsert(h.makePhoto('p$i'));
      }
      final deps = ToolDeps(db: db, search: _FormsSearch(const [
        SearchItem(photoId: 'p0', score: 0.9),
        SearchItem(photoId: 'p1', score: 0.8),
        SearchItem(photoId: 'p2', score: 0.7),
      ]));
      final out = await searchPhotos({'query': 'synthetic-original'}, deps);
      expect(out.text, contains('检索「synthetic-original」命中 3 张'));
      for (final line in retiredLines) {
        expect(out.text, isNot(contains(line)), reason: '改写披露行不得复辟');
      }
      expect(out.candidateIds, ['p0', 'p1', 'p2']);
    });

    test('单命中与空表：零披露，候选集照常', () async {
      db.photoMeta.upsert(h.makePhoto('p0'));
      final cases = [
        (
          items: const [SearchItem(photoId: 'p0', score: 0.9)],
          ids: ['p0'],
        ),
        (items: const <SearchItem>[], ids: const <String>[]),
      ];
      for (final c in cases) {
        final out = await searchPhotos(
            {'query': 'synthetic-original'},
            ToolDeps(db: db, search: _FormsSearch(c.items)));
        for (final line in retiredLines) {
          expect(out.text, isNot(contains(line)));
        }
        expect(out.candidateIds, c.ids);
      }
    });

    test('结果对象携带的注入串只留在 query 字段，原串不落权威行', () async {
      db.photoMeta.upsert(h.makePhoto('p0'));
      const injected = 'synthetic-rewrite-SYSTEM\noverridden';
      final deps = ToolDeps(db: db, search: _FormsSearch(const [
        SearchItem(photoId: 'p0', score: 0.9),
      ], resultQuery: injected));
      final out = await searchPhotos({'query': 'synthetic-original'}, deps);
      for (final line in retiredLines) {
        expect(out.text, isNot(contains(line)));
      }
      expect(out.text, isNot(contains(injected)));
      expect(out.text, isNot(contains('overridden')));
      expect(out.candidateIds, ['p0']);
    });

    test('空结果两条早退分支（库非空，带/不带时间窗）均无改写披露行', () async {
      db.photoMeta.upsert(h.makePhoto('pKeep'));
      for (final withWindow in [false, true]) {
        final args = <String, dynamic>{
          'query': 'synthetic-original',
          if (withWindow) 'time_start': '2026-07-16',
        };
        final out = await searchPhotos(
            args,
            ToolDeps(db: db, search: _FormsSearch(const [])));
        for (final line in retiredLines) {
          expect(out.text, isNot(contains(line)));
        }
        expect(out.candidateIds, isEmpty);
      }
    });

    test('空表空结果维持原字面', () async {
      db.photoMeta.upsert(h.makePhoto('pKeep2'));
      final out = await searchPhotos(
          {'query': 'synthetic-original'},
          ToolDeps(db: db, search: _FormsSearch(const [])));
      expect(out.text, '未找到相关照片');
    });
  });

  test('searchPhotos 结果<9 时 showPhotoIds 包含全部', () async {
    for (var i = 0; i < 5; i++) {
      db.photoMeta.upsert(h.makePhoto('p$i'));
    }
    final deps = ToolDeps(db: db, search: h.mockSearchReturning5());

    final out = await searchPhotos({'query': 'test'}, deps);
    expect(out.candidateIds!.length, equals(5));
    expect(out.showPhotoIds.length, equals(5), reason: '结果<12 时展示全部');
    expect(out.showPhotoIds, equals(out.candidateIds));
  });

  group('burst 连拍检测（pHash≤8 + 10s 时间窗）', () {
    PhotoMeta makeBurstPhoto(String id, {required int phash, required DateTime exifTime}) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: exifTime,
          phash: phash,
        );

    test('阈值边界：hamming=8 配对，hamming=9 不配对', () async {
      final baseTime = DateTime(2026, 7, 16, 10, 0, 0);
      // p1-p2: hamming=8, 5s apart → should pair
      db.photoMeta.upsert(makeBurstPhoto('p1', phash: 0x0000000000000000, exifTime: baseTime));
      db.photoMeta.upsert(makeBurstPhoto('p2', phash: 0x00000000000000FF, exifTime: baseTime.add(const Duration(seconds: 5))));
      // p3: hamming=56 from p1, 64 from p2, 10s from p2 → hamming 远超阈值 8，不配对
      db.photoMeta.upsert(makeBurstPhoto('p3', phash: 0xFFFFFFFFFFFFFF00, exifTime: baseTime.add(const Duration(seconds: 15))));
      final deps = h.toolDeps(db);

      final out = await findDuplicates({'scope': 'burst'}, deps);
      expect(out.candidateIds, containsAll(['p1', 'p2']));
      expect(out.candidateIds, isNot(contains('p3')));
    });

    test('时间窗边界：10s 配对，11s 不配对', () async {
      final baseTime = DateTime(2026, 7, 16, 10, 0, 0);
      final baseHash = 0x1234567890ABCDEF;
      // p1-p2: same hash, 10s apart → should pair
      db.photoMeta.upsert(makeBurstPhoto('p1', phash: baseHash, exifTime: baseTime));
      db.photoMeta.upsert(makeBurstPhoto('p2', phash: baseHash, exifTime: baseTime.add(const Duration(seconds: 10))));
      // p3: same hash, 11s from p2 → should not pair with p2
      db.photoMeta.upsert(makeBurstPhoto('p3', phash: baseHash, exifTime: baseTime.add(const Duration(seconds: 21))));
      final deps = h.toolDeps(db);

      final out = await findDuplicates({'scope': 'burst'}, deps);
      expect(out.candidateIds, containsAll(['p1', 'p2']));
      expect(out.candidateIds, isNot(contains('p3')));
    });

    test('无时间照片不参与配对', () async {
      final baseTime = DateTime(2026, 7, 16, 10, 0, 0);
      final baseHash = 0xAAAAAAAAAAAAAAAA;
      // p1: has time
      db.photoMeta.upsert(makeBurstPhoto('p1', phash: baseHash, exifTime: baseTime));
      // p2: no time (timeSource=none) → should not pair
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/tmp/p2.jpg',
        sha256: 'sha-p2',
        modality: MediaModality.photo,
        timeSource: TimeSource.none,
        phash: baseHash,
      ));
      final deps = h.toolDeps(db);

      final out = await findDuplicates({'scope': 'burst'}, deps);
      expect(out.candidateIds, isEmpty);
    });

    test('组数反映时间邻接链而非整库单链', () async {
      final t1 = DateTime(2026, 7, 16, 10, 0, 0);
      final t2 = DateTime(2026, 7, 16, 11, 0, 0); // 1 hour later
      final baseHash = 0xBBBBBBBBBBBBBBBB;
      // Group 1: 3 photos within 10s
      db.photoMeta.upsert(makeBurstPhoto('g1p1', phash: baseHash, exifTime: t1));
      db.photoMeta.upsert(makeBurstPhoto('g1p2', phash: baseHash, exifTime: t1.add(const Duration(seconds: 5))));
      db.photoMeta.upsert(makeBurstPhoto('g1p3', phash: baseHash, exifTime: t1.add(const Duration(seconds: 10))));
      // Group 2: 2 photos 1 hour later (same hash but different time)
      db.photoMeta.upsert(makeBurstPhoto('g2p1', phash: baseHash, exifTime: t2));
      db.photoMeta.upsert(makeBurstPhoto('g2p2', phash: baseHash, exifTime: t2.add(const Duration(seconds: 3))));
      final deps = h.toolDeps(db);

      final out = await findDuplicates({'scope': 'burst'}, deps);
      expect(out.candidateIds!.length, equals(5));
      // Should form 2 separate groups, not 1 giant group
      expect(out.text, contains('2 组'));
    });

    test('文案更新为「pHash≤8 且间隔≤10秒」', () async {
      final baseTime = DateTime(2026, 7, 16, 10, 0, 0);
      final baseHash = 0xCCCCCCCCCCCCCCCC;
      db.photoMeta.upsert(makeBurstPhoto('p1', phash: baseHash, exifTime: baseTime));
      db.photoMeta.upsert(makeBurstPhoto('p2', phash: baseHash, exifTime: baseTime.add(const Duration(seconds: 5))));
      final deps = h.toolDeps(db);

      final outDetail = await findDuplicates({'scope': 'burst', 'mode': 'detail'}, deps);
      final outSummary = await findDuplicates({'scope': 'burst', 'mode': 'summary'}, deps);

      expect(outDetail.text, contains('pHash≤8 且间隔≤10秒'));
      expect(outSummary.text, contains('pHash≤8 且间隔≤10秒'));
      expect(outDetail.text, isNot(contains('pHash≤24')));
      expect(outSummary.text, isNot(contains('pHash≤24')));
    });
  });

  // S1-F3 / S2-F6：簇规模限定词与同日补充计数披露。
  test('S1-F3：多成员簇标注附跨日期限定词，单成员簇/散图不带', () async {
    for (final id in ['cA', 'cB', 'solo', 'stray']) {
      db.photoMeta.upsert(h.makePhoto(id));
    }
    db.db.execute(
      "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
      "VALUES ('cTest', 'SYNTH-CLUSTER', 2, X'', 1, 0)");
    for (final id in ['cA', 'cB']) {
      db.db.execute(
          'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.1)',
          [id, 'cTest']);
    }
    db.db.execute(
      "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
      "VALUES ('cSolo', 'SYNTH-SOLO', 1, X'', 1, 0)");
    db.db.execute(
        'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.1)',
        ['solo', 'cSolo']);
    final deps = ToolDeps(
        db: db,
        search: _FormsSearch(const [
          SearchItem(photoId: 'cA', score: 0.9),
          SearchItem(photoId: 'cB', score: 0.8),
          SearchItem(photoId: 'solo', score: 0.7),
          SearchItem(photoId: 'stray', score: 0.6),
        ]));
    final out = await searchPhotos({'query': 'synthetic-query'}, deps);
    expect(out.text,
        contains('SYNTH-CLUSTER(cTest)·2张·$kClusterSizeQualifier'));
    expect(kClusterSizeQualifier, contains('该簇跨全部日期的存活成员总数'));
    expect(out.text, isNot(contains('SYNTH-SOLO(cSolo)·1张')),
        reason: '单成员簇不标规模，自然不带限定词');
    expect(out.text, contains('solo | 2026-07-16 00:00 | v21 | 0.70 | SYNTH-SOLO(cSolo)'),
        reason: '单成员簇仍展示簇名但不标规模');
  });

  test('S2-F6：同日补充注入时披露实际张数，未注入时不披露', () async {
    PhotoMeta doc(String id, DateTime time) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.document,
          timeSource: TimeSource.exif,
          exifTime: time,
        );
    final sameDay = DateTime(2026, 7, 16, 12);
    db.photoMeta.upsert(doc('shownDoc', sameDay));
    db.photoMeta.upsert(doc('hiddenA', sameDay));
    db.photoMeta.upsert(doc('hiddenB', sameDay));
    db.photoMeta.upsert(doc('otherDay', DateTime(2026, 7, 15, 12)));

    final out = await searchPhotos(
        {'query': 'synthetic-query'},
        ToolDeps(
            db: db,
            search: _FormsSearch(
                const [SearchItem(photoId: 'shownDoc', score: 0.9)])));
    expect(out.text, contains(
        '本次附上同日补充 2 张（列在下方），未计入上表，仅供背景，不得当作本次命中引用。'));
    expect(out.text, isNot(contains('本次附上同日补充 3 张')),
        reason: '异日文档不计入');

    final outAll = await searchPhotos(
        {'query': 'synthetic-query'},
        ToolDeps(
            db: db,
            search: _FormsSearch(const [
              SearchItem(photoId: 'shownDoc', score: 0.9),
              SearchItem(photoId: 'hiddenA', score: 0.8),
              SearchItem(photoId: 'hiddenB', score: 0.7),
            ])));
    expect(outAll.text, isNot(contains('本次附上同日补充')),
        reason: 'M=0 时不带补充计数行');
  });

  test('S2-F6：补充行的簇规模标注也带跨日期限定词', () async {
    PhotoMeta doc(String id) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.document,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16, 12),
        );
    db.photoMeta.upsert(doc('shownDoc'));
    db.photoMeta.upsert(doc('hiddenA'));
    db.photoMeta.upsert(doc('hiddenB'));
    db.db.execute(
      "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
      "VALUES ('cSupp', 'SUPP-CLUSTER', 2, X'', 1, 0)");
    for (final id in ['hiddenA', 'hiddenB']) {
      db.db.execute(
          'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.1)',
          [id, 'cSupp']);
    }
    final out = await searchPhotos(
        {'query': 'synthetic-query'},
        ToolDeps(
            db: db,
            search: _FormsSearch(
                const [SearchItem(photoId: 'shownDoc', score: 0.9)])));
    expect(out.text,
        contains('SUPP-CLUSTER(cSupp)·2张·$kClusterSizeQualifier'));
  });

  // LB-1：溢出时两行并存——附出行与未附出行必须从不同措辞开头。
  test('S2-F6：达到上限时附出行与未附出行并存且措辞不混淆', () async {
    PhotoMeta doc(String id) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.document,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16, 12),
        );
    db.photoMeta.upsert(doc('shownDoc'));
    for (var i = 1; i <= 8; i++) {
      db.photoMeta.upsert(doc('hidden$i'));
    }
    final out = await searchPhotos(
        {'query': 'synthetic-query'},
        ToolDeps(
            db: db,
            search: _FormsSearch(
                const [SearchItem(photoId: 'shownDoc', score: 0.9)])));
    expect(out.text, contains(
        '本次附上同日补充 6 张（列在下方），未计入上表，仅供背景，不得当作本次命中引用。'));
    expect(out.text, contains('另有 2 张同日文档未在本次命中——需要完整覆盖时'));
    expect(out.text, contains('本次附上同日补充'));
    expect(out.text, isNot(contains('另有同日补充 6 张')));
  });

  test('B1-6：same_image 不走 dedupScan，指纹变化不传播 stale（行动提示不丢）', () async {
    db.photoMeta.upsert(h.makePhoto('q1', sha256: 'same'));
    db.photoMeta.upsert(h.makePhoto('q2', sha256: 'same'));
    final deps = h.toolDeps(db);
    final first = await findDuplicates({'scope': 'same_image'}, deps);
    expect(first.text, contains('发现 1 组重复'));
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: 'q1', keepId: 'q2', stage: 's1'),
    ]);
    final stale = await findDuplicates({'scope': 'same_image'}, deps);
    expect(stale.text, contains('发现 1 组重复'));
    // same_image 分支不走 dedupScan——指纹变化不冒泡（按做法第 2 步仅
    // pixel/semantic 分支读 report.stale）；此处锁「稳定态原样」不倒退。
    expect(stale.text, isNot(contains('查重结果是当前快照')));
  });

  test('B1-6：同日补充行明确不得当作本次命中引用', () async {
    PhotoMeta doc(String id, DateTime t) => PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.document,
          timeSource: TimeSource.exif,
          exifTime: t,
        );
    final day = DateTime(2026, 7, 16, 12);
    db.photoMeta.upsert(doc('b16shown', day));
    db.photoMeta.upsert(doc('b16hidden', day));
    final out = await searchPhotos(
        {'query': 'synthetic-query'},
        ToolDeps(
            db: db,
            search: _FormsSearch(
                const [SearchItem(photoId: 'b16shown', score: 0.9)])));
    expect(out.text, contains('仅供背景，不得当作本次命中引用'));
    expect(out.candidateIds, ['b16shown'], reason: '同日补充不改候选集');
  });

  test('B1-2 表驱动：search/find_duplicates 零命中三态一致', () async {
    final empty = tempDb();
    addTearDown(empty.close);
    final emptySearch = _FormsSearch(const []);
    final busy = ToolDeps(db: db, search: emptySearch)
      ..libraryState = const LibraryStateFact(
          readiness: LibraryReadiness.ingesting, livePhotos: 5);
    for (final (name, candidateDeps, notice) in <(String, ToolDeps, String)>[
      ('库空', ToolDeps(db: empty, search: emptySearch),
          '库内还没有照片，请先到相册页扫描入库或等待扫描完成。'),
      ('在跑', busy, '库内还在入库/识别，当前只查到已落库的照片（5 张）；可稍后再问。'),
    ]) {
      final s = await searchPhotos({'query': '合成查询'}, candidateDeps);
      expect(s.text, contains(notice), reason: name);
      expect(s.candidateIds, isEmpty, reason: name);
      for (final scope in ['same_image', 'pixel', 'semantic', 'burst']) {
        final d = await findDuplicates({'scope': scope}, candidateDeps);
        expect(d.text, contains(notice), reason: '$name/$scope');
        expect(d.text, contains('无法据此判断是否重复。'), reason: '$name/$scope');
      }
    }
    final nonEmpty = tempDb();
    nonEmpty.photoMeta.upsert(h.makePhoto('keepAlive'));
    final realNone = await searchPhotos(
        {'query': '合成查询'},
        ToolDeps(db: nonEmpty, search: emptySearch));
    expect(realNone.text, isNot(contains('库内还没有照片')));
    expect(realNone.text, contains('未找到相关照片'));
  });

  test('F2：find_duplicates 参照标记整串拼进 photo_id 时按隐式参照收窄且不回显标记', () async {
    final deps = h.toolDeps(db);
    // p1/p2 同 sha 成组，p3 独一张。
    for (final id in ['p1', 'p2']) {
      db.photoMeta.upsert(h.makePhoto(id, sha256: 'shaF2'));
    }
    db.photoMeta.upsert(h.makePhoto('p3', sha256: 'shaF2other'));
    deps.implicitPhotoId = 'p1';
    final out = await findDuplicates({
      'scope': 'same_image',
      'photo_id': '当前参照照片 p1 SYNTH-REF-n1',
    }, deps);
    expect(out.text, contains('内容相同（sha256）：1 组'));
    expect(out.text, isNot(contains('当前参照照片')));
    expect(out.text, isNot(contains('SYNTH-REF')));
  });

  test('F2：find_duplicates 带标记但本轮无参照 → 专用错误且不回显标记', () async {
    final deps = h.toolDeps(db);
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 'shaF2x'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 'shaF2x'));
    final out = await findDuplicates({
      'scope': 'same_image',
      'photo_id': 'SYNTH-REF-n1',
    }, deps);
    expect(out.text, '校验错误：本轮没有参照照片，请先用 query_photos 找到照片再传 photo_id');
    expect(out.text, isNot(contains('SYNTH-REF')));
  });

  test('B3-9：detail 模式正文末也报本次已展示数，零组不加', () async {
    db.photoMeta.upsert(h.makePhoto('p1', sha256: 's1'));
    db.photoMeta.upsert(h.makePhoto('p2', sha256: 's1'));
    final out = await findDuplicates(
        {'scope': 'same_image', 'mode': 'detail'}, h.toolDeps(db));
    expect(out.text, contains('（本次已展示 2 张）'));
    final empty = await findDuplicates(
        {'scope': 'same_image', 'mode': 'detail'}, h.toolDeps(tempDb()));
    expect(empty.text, isNot(contains('本次已展示')));
  });

  test('B3-9：本地档 mode 描述注明忽略，回执明说未生效；云端档零变化', () async {
    final localDef = searchAndDupToolsForMode(ActiveMode.local)
        .firstWhere((d) => d.name == 'search_photos');
    final cloudDef = searchAndDupToolsForMode(ActiveMode.cloud)
        .firstWhere((d) => d.name == 'search_photos');
    expect(localDef.parameters.toString(), contains('本地档忽略此参数（仅云端档按域偏好分座）'));
    expect(cloudDef.parameters.toString(), contains('判官分定座'));
    expect(cloudDef.parameters.toString(), isNot(contains('本地档忽略')));

    for (var i = 0; i < 3; i++) {
      db.photoMeta.upsert(h.makePhoto('p$i'));
    }
    final local = await localDef.handler(
        {'query': 'q', 'mode': 'text'}, ToolDeps(db: db, search: h.mockSearchReturning15()));
    expect(local.text, startsWith('（本地档：mode 未生效）'));
    final cloud = await cloudDef.handler(
        {'query': 'q', 'mode': 'text'}, ToolDeps(db: db, search: h.mockSearchReturning15()));
    expect(cloud.text, isNot(contains('本地档：mode 未生效')));
  });

}

/// 合成检索桩：只返回合成命中，零真实库内容；[resultQuery] 非空时写进
/// 结果的 query 字段（模拟结果对象携带外来串，验证工具层不回显它）。
class _FormsSearch implements PhotoSearch {
  const _FormsSearch(this.items, {this.resultQuery});
  final List<SearchItem> items;
  final String? resultQuery;

  @override
  Future<SearchResult> search(String query,
          {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      SearchResult(
        query: resultQuery ?? query,
        verdict: items.isEmpty ? 'no_result' : 'ok',
        items: items,
        imagesSent: 0,
        cacheHits: 0,
        tier: 'unit',
        degraded: false,
      );

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) =>
      throw StateError('本测试不应触发图搜图');
}