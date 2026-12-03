/// S1 extra 事件重建失败入账（review-fix-1 L1）：真实 catch 只写固定
/// 中文原因；管线事件段把失败写进 failedStages 并落一条 recent-errors；
/// renameAll 阶段 B 同样按失败终态收口。异常原文只进 debug 通道。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider, IngestController,
        IngestState, ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

class _OcrVecDone extends OcrVecController {
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {}
}

class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

/// 仿真实 catch 的终态写法（正常返回，不抛），驱动管线读 error 的分支。
class _EventFailureAsState extends EventController {
  @override
  Future<void> rebuild() async {
    state = const EventState(running: false, error: kEventRebuildFailure);
  }
}

class _EventSuccessAsState extends EventController {
  @override
  Future<void> rebuild() async {
    state = const EventState(running: false, nEvents: 1);
  }
}

/// renameAll 阶段 B 用：rebuild 返回但 state.error 非空。
class _VlmEventFailure extends EventController {
  @override
  Future<void> rebuild() async {
    state = const EventState(running: false, error: kEventRebuildFailure);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = <String>[];
  DebugPrintCallback? original;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":1}',
    });
    PipelineController.resetStartupGate();
    original = debugPrint;
    logs.clear();
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
  });

  tearDown(() {
    debugPrint = original!;
    PipelineController.resetStartupGate();
  });

  ProviderContainer makePipelineContainer(AppDatabase db, EventController events) {
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(() => events),
    ]);
  }

  AppDatabase openWithOnePhoto() {
    final tmp = Directory.systemTemp.createTempSync('event_accounting_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: 'p1',
      sha256: 's1',
      modality: MediaModality.photo,
      kind: 'video',
      thumbPath: thumb.path,
    ));
    db.db.execute(
        "INSERT INTO dir_route(dir_name,route,conf,src) VALUES ('Camera','visual',0.9,'test')");
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    return db;
  }

  test('管线事件段：失败终态写 events 段并恰落一条固定原因 recent-error', () async {
    final c = makePipelineContainer(openWithOnePhoto(), _EventFailureAsState());
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    // _appendRecentError 是 unawaited：给它一次短异步窗口再断言。
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(ran, isFalse, reason: '事件重建失败不得报整轮成功');
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.stage, 'events');
    final errors = (await notifier.readRecentErrors())
        .where((e) => e['stage'] == 'events')
        .toList();
    expect(errors.length, 1, reason: '固定原因只落一条，避免双记');
    expect(errors.single['reason'], kEventRebuildFailure);
    expect(jsonEncode(errors.single).contains('Exception'), isFalse,
        reason: '异常原文不进用户可见诊断');
  });

  test('事件成功时管线不记 recent-error，也不误判失败段', () async {
    final c = makePipelineContainer(openWithOnePhoto(), _EventSuccessAsState());
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect((await notifier.readRecentErrors()).where((e) => e['stage'] == 'events'),
        isEmpty, reason: '事件成功路径零记录');
  });

  test('真实 rebuild catch：state.error 固定中文，异常原文只留 debugPrint', () async {
    openWithOnePhoto();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => throw StateError('外部依赖故障')),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(eventControllerProvider.notifier);
    await notifier.rebuild();

    expect(notifier.state.error, kEventRebuildFailure,
        reason: '修复前 state.error=e.toString() 泄漏异常原文');
    expect(logs.any((l) => l.contains('[album-event] error')), isTrue,
        reason: '开发者诊断通道保留原文');
  });

  test('renameAll 阶段 B：rebuild 失败落 phase=error/failed>0，不冒充完成', () async {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    final db = openWithOnePhoto();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      eventControllerProvider.overrideWith(_VlmEventFailure.new),
    ]);
    addTearDown(c.dispose);
    final v0 = c.read(libraryVersionProvider);
    await c.read(eventVlmControllerProvider.notifier).renameAll();
    final s = c.read(eventVlmControllerProvider);

    expect(s.phase, EventVlmPhase.error);
    expect(s.failed, greaterThan(0), reason: '阶段 B 失败必须入账');
    expect(eventVlmSubtitle(s), contains('可稍后重试'),
        reason: '沿用既有中文副标题，不新增 UI 面');
    expect(c.read(libraryVersionProvider), v0 + 1,
        reason: '已落库名字照常刷新');
  });
}
