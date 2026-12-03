// CRACK-suspend（2026-11-14）：后台挂起只在 stage 边界生效——notePaused 置
// 挂起标志，当前阶段收尾后下一个 _beginStage 边界停住：断点保留已完成阶段
// 名（附 pausedAt）、终态 idle 非红底错误；回前台的 runIfNeeded 入场清标志
// 并从断点续跑。本文件锁三件事：
// ① 挂起主例：阶段中切后台 → 下一阶段不启动、checkpoint 带 pausedAt 且
//    停在已完成阶段、终态 idle（不谎报完成也不走红底错误）。
// ② 续跑：同一控制器再次 runIfNeeded 正常跑完 done（挂起标志不残留、
//    下一阶段真执行）。
// ③ 负例：未切后台同序列正常跑完 done（对照①，证明停手真因=挂起标志）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  /// 等 fire-and-forget 的断点写落地（mock prefs 全内存，毫秒级）。
  Future<void> flushCheckpointWrites() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  /// 真实 thumb 文件（_healBrokenThumbs 跳过平台通道）。
  File makeThumb() {
    final tmp = Directory.systemTemp.createTempSync('pipeline_suspend_test');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    return thumb;
  }

  /// 库 fixture：p1 有真实 thumb + 视觉向量、无 ocr_meta 行 → todo 非空
  /// （真跑一轮；对照 pipeline_checkpoint_test 同款）。
  void seedPhoto() {
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: makeThumb().path));
    db.visualVec.upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    db.photoMeta
        .saveDirRoute(dirName: 'Camera', route: '', conf: 0.0, src: 'pass');
  }

  /// 基础 fixture：p1 无 ocr_meta 行 → todo 非空（真跑一轮）；云模式 +
  /// 重聚版本门 v=2（不触发全量重聚）；vectorize 记名假件。
  ProviderContainer makeContainer({
    required _GatedEnrich enrichFake,
    required _VectorizeRecording vectorizeFake,
  }) {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(() => enrichFake),
      eventControllerProvider.overrideWith(() => EventRebuildFake()),
      vectorizeControllerProvider.overrideWith(() => vectorizeFake),
    ]);
  }

  test('① 阶段中切后台：边界停住、下一阶段不启动、断点带 pausedAt、终态 idle',
      () async {
    seedPhoto();
    final entered = Completer<void>();
    final release = Completer<void>();
    final vectorizeFake = _VectorizeRecording();
    final c = makeContainer(
        enrichFake: _GatedEnrich(entered, release),
        vectorizeFake: vectorizeFake);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      c.dispose();
    });
    final notifier = c.read(pipelineControllerProvider.notifier);
    final prefs = await SharedPreferences.getInstance();

    final runFuture = notifier.runIfNeeded();
    await entered.future;
    // 此刻正阻塞在 enrich 阶段内（state.stage=='enrich'）——切后台。
    notifier.notePaused();
    release.complete();
    final ran = await runFuture;
    await flushCheckpointWrites();

    expect(ran, isFalse, reason: '挂起轮未跑完');
    expect(notifier.state.phase, PipelinePhase.idle,
        reason: '挂起终态=空闲：不谎报「完成」也不走红底错误');
    final raw = prefs.getString(checkpointKey);
    expect(raw, isNotNull, reason: '挂起必须保留断点供回前台续跑');
    final cp = jsonDecode(raw!) as Map<String, dynamic>;
    expect(cp['stage'], 'enrich',
        reason: '断点停在已完成阶段（若 vectorize 启动会被覆写成 vectorize）');
    expect(cp['pausedAt'], greaterThan(0), reason: '挂起痕迹必须落盘');
    expect(vectorizeFake.starts, 0, reason: '下一阶段不得启动（挂起主诉=不再后台烧配额）');
  });

  test('② 回前台 runIfNeeded 续跑：挂起标志不残留，断点清、跑完 done', () async {
    seedPhoto();
    final entered = Completer<void>();
    final release = Completer<void>();
    final vectorizeFake = _VectorizeRecording();
    final c = makeContainer(
        enrichFake: _GatedEnrich(entered, release),
        vectorizeFake: vectorizeFake);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      c.dispose();
    });
    final notifier = c.read(pipelineControllerProvider.notifier);
    final prefs = await SharedPreferences.getInstance();

    // 先制造一轮挂起（同①）。
    final runFuture = notifier.runIfNeeded();
    await entered.future;
    notifier.notePaused();
    release.complete();
    await runFuture;
    await flushCheckpointWrites();
    expect(prefs.getString(checkpointKey), isNotNull);

    // 回前台：resumed 通道的 runIfNeeded——入场清标志，从断点续跑。
    final resumed = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(resumed, isTrue, reason: '回前台自动续跑');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(vectorizeFake.starts, 1,
        reason: '续跑轮下一阶段真执行（挂起标志若残留会再次在边界停住）');
    expect(prefs.getString(checkpointKey), isNull, reason: '跑完 done 清断点');
  });

  test('③ 负例：未切后台时同序列正常跑完 done', () async {
    seedPhoto();
    final entered = Completer<void>();
    final release = Completer<void>();
    final vectorizeFake = _VectorizeRecording();
    final c = makeContainer(
        enrichFake: _GatedEnrich(entered, release),
        vectorizeFake: vectorizeFake);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      c.dispose();
    });
    final notifier = c.read(pipelineControllerProvider.notifier);
    final prefs = await SharedPreferences.getInstance();

    final runFuture = notifier.runIfNeeded();
    await entered.future;
    // 不 notePaused——直接放行。
    release.complete();
    final ran = await runFuture;
    await flushCheckpointWrites();

    expect(ran, isTrue, reason: '未切后台=全序列正常');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(vectorizeFake.starts, 1, reason: '下一阶段正常执行');
    expect(prefs.getString(checkpointKey), isNull, reason: '成功运行清断点');
  });
}

/// 门控 enrich：阻塞在 start() 内，构造「阶段中途切后台」窗口（照抄
/// pipeline_checkpoint_test 的既有假件）。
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

/// events 假件：空转（测试环境无事件链依赖）。
class EventRebuildFake extends EventController {
  @override
  Future<void> rebuild() async {}
}

/// vectorize 记名假件：记 start 次数，不执行真实向量链。
class _VectorizeRecording extends VectorizeController {
  int starts = 0;

  @override
  Future<void> start() async {
    starts++;
  }
}
