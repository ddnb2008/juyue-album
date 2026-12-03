// T20 管线阶段断点（pipeline_stage_checkpoint）：进程在管线中途被杀后，
// _computeTodoIds 只认 vec/ocr 两个完成标记，下轮空 todo 会 noop、后段
// （dedup2…evtidx）永不补跑，库停在半截。本文件锁四件事：
// ① 断点随阶段切换写入；error 终态保留（上轮没跑完=真中断）。
// ② done 终态清除（成功运行不留「中断」假信号）。
// ③ 残留断点让空 todo 不再 noop 且后段真执行（修复本体）。
// ③ 残留断点让空 todo 不再 noop 且后段真执行（修复本体）。
// ④ ③的控制组：同库同 prefs 只去掉断点 → 仍是干净 noop（回归守卫，
//    证明③的通过真依赖断点读取，不是空转放行）。
// ⑤ 连败封顶：failCount>=2 时自动补跑暂停，force 手动重试清零。
// ⑥ notePaused 只在真在跑时落 pausedAt，空闲态不写幻影断点。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/classify/cluster_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/dedup/dedup_pre.dart'
    show rebuildMergeStage1;
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, ingestControllerProvider, IngestController,
        IngestState, IngestPhase;
import 'package:shared_preferences/shared_preferences.dart';
// 传递依赖，仅供测试注入 prefs 故障（#226）。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../../helpers/db_kit.dart';

const checkpointKey = 'pipeline_stage_checkpoint';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = tempDb();
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  /// 等 fire-and-forget 的断点写/清落地（mock prefs 全内存，毫秒级）。
  Future<void> flushCheckpointWrites() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  /// 真实 thumb 文件（_healBrokenThumbs 跳过平台通道）。
  File makeThumb() {
    final tmp =
        Directory.systemTemp.createTempSync('pipeline_checkpoint_test');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    return thumb;
  }

  /// 基础 fixture：vec/ocr 向量齐 + 目录路由已缓存（carrier 0.5 层不出网）
  /// + 可注入控制器换假件（enrich 空转 / events 可砸 / recluster 记名）。
  /// 云模式 + 重聚版本门 v=2（不触发全量重聚）。
  /// 向量维度用生产口径（visual 1152 / ocr_full 1024）——DAO 有 BLOB
  /// 维度校验，错维度会让 cluster 阶段在消费点直接抛（读不到假件调用）。
  void seedPhoto() {
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: makeThumb().path));
    db.visualVec
        .upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    db.photoMeta
        .saveDirRoute(dirName: 'Camera', route: '', conf: 0.0, src: 'pass');
  }

  ProviderContainer makeContainer({
    required ClusterReclusterFake clusterFake,
    bool eventsThrow = false,
    Map<String, Object> prefsSeed = const {},
  }) {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
      ...prefsSeed,
    });
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(() => EnrichFake()),
      eventControllerProvider.overrideWith(
          () => EventRebuildFake(throwOnRebuild: eventsThrow)),
      clusterControllerProvider.overrideWith(() => clusterFake),
    ]);
  }

  test('① 断点随阶段切换写入；error 终态保留', () async {
    seedPhoto();
    // p1 无 ocr_meta 行 → todo 非空（真跑一轮）。events 假件砸 rebuild：
    // 'events' 是最后一个完成切换的阶段，error 路径不清断点。
    final c = makeContainer(
        clusterFake: ClusterReclusterFake(), eventsThrow: true);
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isFalse, reason: 'events 砸 → error 路径返回 false');
    expect(notifier.state.phase, PipelinePhase.error);
    final raw = prefs.getString(checkpointKey);
    expect(raw, isNotNull, reason: 'error 终态保留断点——下轮空 todo 据此补跑');
    final json = jsonDecode(raw!) as Map<String, dynamic>;
    expect(json['stage'], 'events', reason: '断点记录最后进入的阶段');
    expect(json['startedAt'], greaterThan(0));
    expect(json['failCount'], 1, reason: 'run 级 catch 累计连续失败次数');
    expect(json['lastFailedAt'], greaterThan(0),
        reason: '失败时刻须落盘，供追溯');
  });

  test('② 跑完 done 清除断点（成功运行不留「中断」假信号）', () async {
    seedPhoto();
    // 无 ocr_meta 行 → todo 非空，真跑一轮；全链走完 = done。
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake);
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isTrue);
    expect(notifier.state.phase, PipelinePhase.done);
    expect(fake.reclusterCalls, 1, reason: '后段（cluster 阶段）确实执行');
    expect(prefs.getString(checkpointKey), isNull,
        reason: 'done 必清断点，否则每次启动都被误判为中断');
  });

  test('③ 残留断点 + 空 todo → 不再 noop，补跑后段（修复本体）', () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    // vec/ocr 全齐 = todo 空（修复前此处必 noop），断点残留在 vectorize
    // = 模拟上轮后段被杀。
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake, prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000}',
    });
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isTrue, reason: '有断点不得 noop——无此修复此处为 false（见④）');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(fake.reclusterCalls, 1, reason: '后段确实补跑（cluster 阶段执行）');
    expect(prefs.getString(checkpointKey), isNull,
        reason: '补跑完成 = done = 清断点');
  });

  test('③b 补跑完成后的下一次自动轮 = 干净 noop（P3：尾段白烧终态锁）',
      () async {
    // 2026-11-15 P3：diag-enrich 实锤 pending=0 的自动轮每次白烧 92-135s
    // 尾段（dedup1+dedup2+evtidx），resume/sync 完成即触发——机制=残留
    // 断点让补跑反复发生。断点一旦被成功的补跑清掉，后续自动轮必须回到
    // 零阶段 noop（④语义），白烧不得随触发无限复发。
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake, prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000}',
    });
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    expect(await notifier.runIfNeeded(), isTrue, reason: '第一轮：断点补跑');
    await flushCheckpointWrites();
    expect(prefs.getString(checkpointKey), isNull);

    expect(await notifier.runIfNeeded(), isFalse,
        reason: '第二轮：无新工作=零阶段 noop，尾段不得再烧');
    expect(notifier.state.phase, PipelinePhase.idle);
    expect(fake.reclusterCalls, 1, reason: '补跑恰一次，第二轮不得进任何阶段');
  });


  /// B2r3：完全 enriched 的照片（vec/ocr 齐 + todo 空），在扫描会话用过
  /// 流 enrich（streamEnrichPending=true）后，扫后整轮必须真跑、且全表
  /// dedup1 恰好一次；消费旗标后第二轮回干净 no-op。
  test('B2r3: 流会话空 todo → 扫后整轮跑全表 dedup1 一次，随后旗标清除回 noop',
      () async {
    seedPhoto();
    // vec/ocr 全齐 → todo=0；无断点 → 修复前必 no-op（ran=false、stage1=0）。
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));

    var stage1Calls = 0;
    final fakeIngest = _StreamFlagIngest(const IngestState(
        phase: IngestPhase.done, streamEnrichPending: true));
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(() => fakeIngest),
      enrichControllerProvider.overrideWith(() => EnrichFake()),
      eventControllerProvider.overrideWith(() => EventRebuildFake()),
      clusterControllerProvider.overrideWith(() => ClusterReclusterFake()),
    ]);
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    notifier.debugStage1Spy = (db) async {
      stage1Calls++;
      await rebuildMergeStage1(db);
    };

    // 真路径：无 force、无断点，仅靠流会话旗标绕过空 todo no-op。
    expect(await notifier.runIfNeeded(), isTrue,
        reason: '流会话 enrich 完的扫后轮必须真跑，即使 todo=0');
    await flushCheckpointWrites();
    expect(stage1Calls, 1, reason: '全表 dedup1 恰好一次（跨页重复对靠它兜住）');
    expect(c.read(ingestControllerProvider).streamEnrichPending, isFalse,
        reason: 'dedup1 段消费即清旗标，不得留到下轮');

    // 第二轮：todo 仍空、旗标已清 → 干净 no-op（Plan C T2 语义不回归）。
    expect(await notifier.runIfNeeded(), isFalse);
    expect(stage1Calls, 1, reason: '第二轮不得再跑全表 dedup1');
    expect(notifier.state.phase, PipelinePhase.idle);
  });

  test('B2r3 控制组: 空 todo 无流旗标 → 仍干净 no-op（Plan C T2 不回归）',
      () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    var stage1Calls = 0;
    final fakeIngest = _StreamFlagIngest(const IngestState(phase: IngestPhase.done));
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(() => fakeIngest),
      enrichControllerProvider.overrideWith(() => EnrichFake()),
      eventControllerProvider.overrideWith(() => EventRebuildFake()),
      clusterControllerProvider.overrideWith(() => ClusterReclusterFake()),
    ]);
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    notifier.debugStage1Spy = (db) async {
      stage1Calls++;
      await rebuildMergeStage1(db);
    };

    expect(await notifier.runIfNeeded(), isFalse);
    expect(stage1Calls, 0, reason: '无流 enrich 的空扫/普通增量不得跑 dedup1');
    expect(notifier.state.phase, PipelinePhase.idle);
    expect(c.read(ingestControllerProvider).streamEnrichPending, isFalse);
  });

  test('④ 无断点 + 空 todo → 干净 noop（③的控制组，回归守卫）', () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    // 与③完全同库，只去掉断点。mock prefs 不含 checkpointKey。
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake);
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();

    expect(ran, isFalse, reason: '无断点 + 空 todo = 真 noop（不得每次启动都跑全链）');
    expect(notifier.state.phase, PipelinePhase.idle);
    expect(fake.reclusterCalls, 0, reason: 'noop 不得进入任何阶段');
    expect(prefs.getString(checkpointKey), isNull);
  });

  test('⑤ 连败 2 次后自动补跑暂停，force 手动重试清零并放行', () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake, prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000,'
              '"failCount":2,"lastFailedAt":1710000000123}',
    });
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final autoRan = await notifier.runIfNeeded();
    await flushCheckpointWrites();
    expect(autoRan, isFalse, reason: '连续失败封顶后不得每次冷启烧整条付费链');
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.stage, 'vectorize');
    expect(notifier.state.error, contains('自动重试已暂停'));
    expect(fake.reclusterCalls, 0, reason: '暂停时不得进入任何阶段');
    final pausedCp = jsonDecode(prefs.getString(checkpointKey)!)
        as Map<String, dynamic>;
    expect(pausedCp['failCount'], 2);
    expect(pausedCp['lastFailedAt'], 1710000000123,
        reason: '暂停不覆写上次失败时刻');

    final forcedRan = await notifier.runIfNeeded(force: true);
    await flushCheckpointWrites();
    expect(forcedRan, isTrue, reason: '手动继续必须绕过暂停门');
    expect(fake.reclusterCalls, 1, reason: 'force 后后段真补跑');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(prefs.getString(checkpointKey), isNull,
        reason: '成功一轮清断点（连败计数随之归零）');
  });

  test('⑥ notePaused：真在跑落 pausedAt，空闲不写幻影断点', () async {
    seedPhoto();
    final prefs = await SharedPreferences.getInstance();
    final cIdle = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(cIdle.dispose);
    final idleNotifier = cIdle.read(pipelineControllerProvider.notifier);
    idleNotifier.notePaused();
    await flushCheckpointWrites();
    expect(prefs.getString(checkpointKey), isNull,
        reason: '空闲态切后台不得制造下次启动误重跑的断点');

    // 真在跑：门控 enrich 让 _inFlight=true，且不让任何阶段写点落地。
    final entered = Completer<void>();
    final release = Completer<void>();
    SharedPreferences.setMockInitialValues({});
    final runPrefs = await SharedPreferences.getInstance();
    final cRun = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider
          .overrideWith(() => _GatedEnrich(entered, release)),
      eventControllerProvider.overrideWith(() => EventRebuildFake()),
      clusterControllerProvider
          .overrideWith(() => ClusterReclusterFake()),
    ]);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      cRun.dispose();
    });
    final runningNotifier = cRun.read(pipelineControllerProvider.notifier);
    final runFuture = runningNotifier.runIfNeeded();
    await entered.future;
    runningNotifier.notePaused();
    // notePaused 排在断点写链里；等链上先前写点落完再读。
    for (var i = 0; i < 20; i++) {
      final v = runPrefs.getString(checkpointKey);
      if (v != null && (jsonDecode(v) as Map)['pausedAt'] != null) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final raw = runPrefs.getString(checkpointKey);
    expect(raw, isNotNull, reason: '真在跑切后台必须落盘 paused 痕迹');
    final cp = jsonDecode(raw!) as Map<String, dynamic>;
    expect(cp['pausedAt'], greaterThan(0));
    release.complete();
    await runFuture;
    await flushCheckpointWrites();
  });

  test('⑦ todo 非空=新工作=新预算：failCount=2 门上落零放行（P2 回归）',
      () async {
    // 2026-11-15 P2 改判（取代 algorithm-lens F1 在 todo 非空腿的旧语义，
    // 改动依据=diag-enrich 裁决：恒败尾段不得冻结新照片的自动 enrich；
    // todo=0 纯补跑腿的封顶门不变，见⑤）。
    // fixture：有照片但无 ocr_meta（todo 非空）+ 断点 failCount=2。
    seedPhoto();
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake, prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000,'
              '"failCount":2,"lastFailedAt":1710000000123}',
    });
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isTrue, reason: '有新工作不得被上一轮的连败计数挡住');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(fake.reclusterCalls, 1, reason: '放行后全链真跑（新照片得到处理）');
    expect(prefs.getString(checkpointKey), isNull, reason: 'done 清断点');
  });

  test('⑦b 放行的落账形态：重置后失败从 0 起算，不叠加旧计数', () async {
    seedPhoto();
    final fake = ClusterReclusterFake();
    final c = makeContainer(
        clusterFake: fake,
        eventsThrow: true, // events 砸 → run 级 error（①同款）
        prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000,'
              '"failCount":2,"lastFailedAt":1710000000123}',
    });
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isFalse);
    expect(notifier.state.phase, PipelinePhase.error);
    final cp =
        jsonDecode(prefs.getString(checkpointKey)!) as Map<String, dynamic>;
    expect(cp['failCount'], 1,
        reason: '门上落零（2→0）后本轮失败 +1=1；未落零则是 3——证明重置真落盘');
  });

  test('⑧ reenrich 是显式人工命令：force 绕过连败封顶门', () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    final fake = ClusterReclusterFake();
    final c = makeContainer(clusterFake: fake, prefsSeed: {
      checkpointKey:
          '{"stage":"vectorize","startedAt":1710000000000,"runId":1710000000000,'
              '"failCount":2,"lastFailedAt":1710000000123}',
    });
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final result = await notifier.reenrich();

    expect(result, 'reenrich done',
        reason: '刚清完 OCR 表却被上一轮 failCount 挡回 = 库里全空且不再自动跑');
    expect(notifier.state.phase, PipelinePhase.done);
  });

  test('⑨ race F4：stage 为空的窗口切后台不写 stage=空 断点', () async {
    seedPhoto();
    final entered = Completer<void>();
    final release = Completer<void>();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    final prefs = await SharedPreferences.getInstance();
    final cRun = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider
          .overrideWith(() => _GatedEnrich(entered, release)),
      eventControllerProvider.overrideWith(() => EventRebuildFake()),
      clusterControllerProvider
          .overrideWith(() => ClusterReclusterFake()),
    ]);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      cRun.dispose();
    });
    final notifier = cRun.read(pipelineControllerProvider.notifier);
    final runFuture = notifier.runIfNeeded();
    await entered.future;
    // 构造真实窗口：runIfNeeded 置 running 后、首个阶段写点前（跨
    // _healBrokenThumbs 全库 IO 的秒级窗口），state.stage 仍是空串。
    // 此时若已写到 'start' 断点，手动覆写成「有阶段的在位断点」再触发
    // notePaused——F4 的后果正是这笔写把在位断点的 stage 名抹掉。
    await flushCheckpointWrites();
    notifier.state = notifier.state.copyWith(stage: '');
    await prefs.setString(checkpointKey, '{"stage":"enrich","failCount":1}');
    notifier.notePaused();
    await flushCheckpointWrites();
    final cp = jsonDecode(prefs.getString(checkpointKey)!) as Map<String, dynamic>;
    expect(cp['stage'], 'enrich',
        reason: 'stage 为空时切后台不得覆掉在位断点的阶段名');
    expect(cp['pausedAt'], isNull,
        reason: '没有阶段可记就不落 pausedAt（幻影暂停=下次启动误判中断态）');
    release.complete();
    await runFuture;
    await flushCheckpointWrites();
  });

  test('⑩ race F5：_resetFailureCount 的读在串行链内（源级锁）', () {
    // 时序锁：链外读与链内读的交错窗口只有一次微任务宽（mock prefs 全
    // 内存），行为测试不可稳复现——锁源码形态（仓库既有 idiom，见
    // t5_stage_slug_lock_test）。判据：方法体内先见 _enqueueCheckpoint、
    // 后见 _readCheckpoint，且不得再有 `await _checkpointChain;` 链外等。
    final src = File('lib/features/pipeline/pipeline_controller.dart')
        .readAsStringSync();
    final start = src.indexOf('Future<void> _resetFailureCount() async {');
    expect(start, greaterThanOrEqualTo(0));
    final body = src.substring(start, src.indexOf('\n  }', start));
    final enqueue = body.indexOf('_enqueueCheckpoint(');
    final read = body.indexOf('_readCheckpoint(');
    expect(enqueue, greaterThanOrEqualTo(0));
    expect(read, greaterThan(enqueue),
        reason: '读必须在入队闭包内（对齐 _restoreReenrichMarker），'
            '链外读会被并发写点用陈旧读数覆掉');
    expect(body.contains('await _checkpointChain;'), isFalse,
        reason: '链外等链再读=旧写法，已修');
  });

  test('⑪ #226：断点清除失败（remove 恒败）不再报 done——落中文 error',
      () async {
    // data-opus F3（#226）另一半：remove 返 false/抛异常（存储压力）时
    // 旧代码吞掉仍报 done——假断点每轮补跑全尾段且用户无从得知。修后
    // done 与清除成功绑定：清不掉就落 error 相位+中文原因。
    seedPhoto();
    final c = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(c.dispose);
    // SharedPreferences 的写操作在调用时刻实时转发到平台 store，读走
    // 实例内缓存——先 getInstance 建缓存实例，再换掉平台 store 即可拦到
    // _clearCheckpoint 的 remove，且不干扰本轮的断点 setString。
    await SharedPreferences.getInstance(); // 建缓存实例（此后读走实例缓存）
    final realStore = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RemoveFailStore.withData(
        const {});
    addTearDown(() => SharedPreferencesStorePlatform.instance = realStore);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isFalse,
        reason: '断点清不掉不得谎报 done（下轮空 todo 会按假断点补跑全尾段）');
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.error, contains('断点清除失败'),
        reason: '用户须看到中文原因才知道本轮清理实际未落盘');
    expect(notifier.state.stage, 'evtidx',
        reason: '本轮已跑到最后一个阶段——未 done 的唯一原因是断点清除失败');
  });
}

/// remove 恒败的 prefs store：模拟存储压力平台（写照常、清不掉）。
class _RemoveFailStore extends InMemorySharedPreferencesStore {
  _RemoveFailStore.withData(super.data) : super.withData();

  @override
  Future<bool> remove(String key) async => false;
}

/// enrich 假件：空转返回（测试环境无 MaaS/平台通道）。
/// B2r3：可控流会话旗标的摄入替身（state 可写，供管线消费断言）。
class _StreamFlagIngest extends IngestController {
  _StreamFlagIngest(this.initial);
  final IngestState initial;

  @override
  IngestState build() => initial;
}

class EnrichFake extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
}

/// 门控 enrich：阻塞在 start() 内，构造真 _inFlight=true 的运行窗口。
class _GatedEnrich extends EnrichController {
  _GatedEnrich(this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    entered.complete();
    await release.future;
    return const [];
  }
}

/// events 假件：rebuild 可砸（锁 error 终态断点保留）或空转（走 done）。
class EventRebuildFake extends EventController {
  EventRebuildFake({this.throwOnRebuild = false});

  final bool throwOnRebuild;

  @override
  Future<void> rebuild() async {
    if (throwOnRebuild) {
      throw StateError('events rebuild boom (T20 test)');
    }
  }
}

/// recluster 假件：记名不执行（测试环境无聚类链依赖）。
class ClusterReclusterFake extends ClusterController {
  int reclusterCalls = 0;

  @override
  Future<bool> recluster({ClusterFallback? onFallback}) async {
    reclusterCalls++;
      return true;
  }
}
