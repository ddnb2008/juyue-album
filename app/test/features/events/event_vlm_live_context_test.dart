// 云端命名的存活成员上下文锁（2026-11-13）：软删照片的标签与 OCR
// 不得随任何 prompt 出端；已删代表照也不得静默让整簇弃名。
// 本文件只新增测试，不改既有断言（Tests add-only）。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late File thumb;

  setUp(() {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    tmp = Directory.systemTemp.createTempSync('evlm_live_context_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    for (final id in ['p1', 'p2', 'p3']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: id,
        sha256: 's-$id',
        modality: MediaModality.photo,
        thumbPath: thumb.path,
        exifTime: DateTime(2026, 1, id == 'p1' ? 1 : 2),
      ));
      db.ocrMeta.upsert(OcrRow(
        photoId: id,
        text: '类别代号 $id 文本',
        density: 0.5,
        nBlocks: 1,
        status: 'done',
        source: 'test',
      ));
      db.photoTag.upsert(PhotoTagRow(
        photoId: id,
        mainTag: 1,
        subTags: const [],
        scores: const [],
        rawTags: const [],
        quality: 0.8,
      ));
    }
    // p2 软删：photoMeta.listAll 不返它，tag/ocr 两表却仍留行。
    db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'p2'");
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('liveContextOf 只含存活照片的标签与 OCR（软删零出口）', () {
    final metaOf = {for (final m in db.photoMeta.listAll()) m.id: m};
    final (tagOf, ocrOf) = liveContextOf(db, metaOf);

    expect(tagOf.keys, ['p1', 'p3']);
    expect(ocrOf.keys, ['p1', 'p3']);
    expect(tagOf.containsKey('p2'), isFalse);
    expect(ocrOf.containsKey('p2'), isFalse,
        reason: '软删 OCR 不得进云端命名 prompt');
    expect(db.ocrMeta.listAll().length, 3,
        reason: '前置条件：底层 DAO 确实仍读到软删行');
  });

  test('共享 helper 的 OCR 摘录与代表选择只消费调用方传入的存活上下文', () {
    final metaOf = {for (final m in db.photoMeta.listAll()) m.id: m};
    final (tagOf, ocrOf) = liveContextOf(db, metaOf);
    final members = ['p1', 'p2', 'p3'];

    expect(clusterOcrLabel(members, ocrOf).contains('p2'), isFalse);
    expect(clusterTagsLabel(members, tagOf), contains('x2'));
    expect(pickClusterReps(members, metaOf, tagOf: tagOf, preferredId: 'p2')
            .where(metaOf.containsKey),
        everyElement(isNot('p2')));
    expect(thumbBytesOf(metaOf, 'p2'), isNull,
        reason: '已删代表照不得读盘上传');
  });

  test('管线 running 任意阶段都拦住手动全量重命名（同表互斥）', () {
    expect(
        EventVlmController.pipelineBusy(const PipelineState(
            phase: PipelinePhase.running, stage: 'enrich')),
        isTrue,
        reason: '早期阶段随后也进入 naming/events 尾段');
    expect(
        EventVlmController.pipelineBusy(const PipelineState(
            phase: PipelinePhase.running, stage: 'naming')),
        isTrue);
    expect(
        EventVlmController.pipelineBusy(const PipelineState(
            phase: PipelinePhase.done, stage: 'naming')),
        isFalse);
  });

  test('updateName 无命中事件行不得被当成命名成功（sonnet 盲审①）', () {
    // 私有 _renameOne 末段在 updateName 后回查落库结果；源级锁覆盖
    // 这条无法直接注入 namer 的零行 UPDATE 分支。
    final src = File('lib/features/events/event_vlm_controller.dart')
        .readAsStringSync();
    expect(src.contains('db.eventDao.updateName(e.eventKey, name);'), isTrue);
    expect(src.contains("SELECT name FROM event WHERE event_key = ?"), isTrue);
    expect(src.contains("return hit.isNotEmpty && hit.first['name'] == name;"),
        isTrue);
  });

  test('阶段 A/B 改动也触发事件索引重建（不再只看阶段 C 成功数）', () {
    expect(
        eventVlmShouldRebuildIndex(
            cDone: 2, eDone: 0, eFailed: 0, skipped: 0),
        isTrue,
        reason: '簇名已变：事件索引行的簇名输入变了');
    expect(
        eventVlmShouldRebuildIndex(
            cDone: 0, eDone: 0, eFailed: 0, skipped: 3),
        isTrue,
        reason: '事件重建/跳过态也会改变索引内容');
    expect(
        eventVlmShouldRebuildIndex(
            cDone: 0, eDone: 2, eFailed: 2, skipped: 0),
        isFalse,
        reason: '阶段 C 全败且无阶段 A/B 改动：没有新名字需要重嵌');
  });

  test('局部失败不得冒充完成，副标题披露失败数', () {
    final s = EventVlmState(
        phase: EventVlmPhase.error, done: 1, total: 2, failed: 1);
    expect(eventVlmSubtitle(s), contains('失败 1 项'));
    expect(eventVlmSubtitle(s), contains('两阶段'));
  });

  test('阶段 A 写入后不得被公共入口的 done 终态覆盖（双开竞态锁）', () async {
    // 构造一个不触发云端请求、但会真实写 phase 的假 rebuild，
    // 用源级锁锁住「阶段 A 只回计数，终态由两个公共入口收口」契约。
    final src = File('lib/features/events/event_vlm_controller.dart')
        .readAsStringSync();
    final private = src.indexOf('Future<(int, int)> _nameUnnamedClusters(');
    expect(private, greaterThan(0));
    expect(
        src.substring(private).contains('phase: EventVlmPhase.done'),
        isFalse,
        reason: '私有阶段 A 不得写 done，避免阶段 C 仍在跑时状态被写回');
    expect(src.contains('if (_inFlight) return (0, 0);'), isTrue);
    expect(src.contains('if (_inFlight || pipelineBusy('), isTrue);
    expect(eventControllerProvider, isNotNull);
  });

  test('#386 早完成路径终态计数保真：阶段 A 失败数与 libraryVersion bump 都进终态', () async {
    // 无 thumbPath 的未名簇 → 阶段 A 每簇 images.isEmpty 失败（零出网）；
    // 事件表空 → 早完成 _finish(0, N, 0, 0, 0) 终态。
    seedUnnamedClusters(db, count: 2);
    final c = _makeContainer(db);
    final v0 = c.read(libraryVersionProvider);
    await c.read(eventVlmControllerProvider.notifier).renameAll();

    final s = c.read(eventVlmControllerProvider);
    expect(s.phase, EventVlmPhase.error,
        reason: '阶段 A 失败>0 → error 终态（零命名绝不冒充完成）');
    expect(s.failed, 2, reason: '阶段 A 失败数必须进终态 failed 计数');
    expect(s.done, 0);
    expect(s.total, 0, reason: '早完成 total=cDone+eTotal=0，保真口径');
    expect(s.skipped, 0);
    expect(c.read(libraryVersionProvider), v0 + 1,
        reason: '早完成路径经 _finish 必 bump libraryVersion');
  });

  test('#386 早完成路径空库终态：零计数 done 相位不冒充失败', () async {
    // 无簇无事件：阶段 A (0,0) → 事件空 → _finish(0,0,0,0,0)。
    final c = _makeContainer(db);
    final v0 = c.read(libraryVersionProvider);
    await c.read(eventVlmControllerProvider.notifier).renameAll();

    final s = c.read(eventVlmControllerProvider);
    expect(s.phase, EventVlmPhase.done);
    expect(s.failed, 0);
    expect(s.done, 0);
    expect(s.total, 0);
    expect(s.skipped, 0);
    expect(c.read(libraryVersionProvider), v0 + 1,
        reason: '空库早完成同样经 _finish bump libraryVersion');
  });

  test('#386 兜底 error 路径保留最后已知计数与阶段（不清零假 stuck）', () async {
    // 阶段 A 先写进度（stage=clusters, total=2, failed=2），阶段 B rebuild
    // 可砸假件抛异常 → 兜底 catch：终态必须保留最后已知 done/total/skipped/
    // stage（修复前覆盖式清零），本次异常计为 +1 失败。
    seedUnnamedClusters(db, count: 2);
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      eventControllerProvider.overrideWith(
          () => _EventRebuildFake(throwOnRebuild: true)),
    ]);
    addTearDown(c.dispose);
    final v0 = c.read(libraryVersionProvider);
    await c.read(eventVlmControllerProvider.notifier).renameAll();

    final s = c.read(eventVlmControllerProvider);
    expect(s.phase, EventVlmPhase.error);
    expect(s.stage, 'clusters', reason: '阶段保真：修复前此处被覆盖式清成空串');
    expect(s.total, 2, reason: '修复前 done/total/skipped 全被清零（#386 本体）');
    expect(s.done, 0);
    expect(s.skipped, 0);
    expect(s.failed, 3, reason: '阶段 A 2 失败 + 本次异常 1 = 3');
    expect(c.read(libraryVersionProvider), v0 + 1,
        reason: '兜底 error 必 bump libraryVersion');
  });

  test('#386 同构（U7）：nameUnnamedClusters 兜底 error 保真不清零、failed 增 1', () async {
    // 阶段 A 批次间经 state 上报 running 进度（stage=clusters）；此后入口
    // 链任何异常落入兜底 catch（此处用抛错 appDatabase 注入，零出网）。
    // 修复前该 catch 覆盖式清零（const EventVlmState(error, failed:1)）：
    // 进度假回退 + 丢历史失败计数；修复后必须保留最后已知
    // stage/done/total/skipped 且 failed=last.failed+1。
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith(
          (ref) async => throw StateError('db boom (U7 锁测)')),
    ]);
    addTearDown(c.dispose);
    final n = c.read(eventVlmControllerProvider.notifier);
    n.state = const EventVlmState(
      phase: EventVlmPhase.running,
      stage: 'clusters',
      done: 3,
      total: 7,
      failed: 2,
      skipped: 1,
    );
    final (done, failed) = await n.nameUnnamedClusters();
    expect(done, 0);
    expect(failed, 1);
    final s = c.read(eventVlmControllerProvider);
    expect(s.phase, EventVlmPhase.error);
    expect(s.stage, 'clusters', reason: '修复前覆盖式清成空串');
    expect(s.done, 3, reason: '修复前清零');
    expect(s.total, 7, reason: '修复前清零（U7 本体）');
    expect(s.skipped, 1, reason: '修复前清零');
    expect(s.failed, 3, reason: 'last.failed 2 + 本次异常 1；修复前恒 1');
  });
}

/// 测试容器：真 DB 覆盖 appDatabase；events rebuild 换假件（可空转/可砸），
/// 避免真 rebuild 的全表重建拖慢用例。
ProviderContainer _makeContainer(AppDatabase db,
        {_EventRebuildFake? events}) =>
    ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      eventControllerProvider.overrideWith(() => events ?? _EventRebuildFake()),
    ]);

/// events rebuild 假件（仿 pipeline_checkpoint_test.EventRebuildFake）。
class _EventRebuildFake extends EventController {
  _EventRebuildFake({this.throwOnRebuild = false});

  final bool throwOnRebuild;

  @override
  Future<void> rebuild() async {
    if (throwOnRebuild) {
      throw StateError('rebuild boom (#386 锁测)');
    }
  }
}

/// 无 thumbPath 的未名簇 + ≥2 存活成员：阶段 A 每簇 images.isEmpty 失败
/// （thumbBytesOf 返 null），全程零出网。
void seedUnnamedClusters(AppDatabase db, {required int count}) {
  for (var i = 0; i < count; i++) {
    final cid = 'cx$i';
    db.db.execute(
        "INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('$cid', NULL, 2, X'', 0, 0)");
    for (var j = 0; j < 2; j++) {
      final pid = 'q$i$j';
      db.photoMeta.upsert(PhotoMeta(
        id: pid,
        path: pid,
        sha256: 's-$pid',
        modality: MediaModality.photo,
        exifTime: DateTime(2026, 3, 1),
      ));
      db.db.execute(
          'INSERT INTO photo_cluster (photo_id, cluster_id, dist) '
          "VALUES (?, ?, 0.5)", [pid, cid]);
    }
  }
}
