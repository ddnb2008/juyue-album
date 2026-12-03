/// A6：回前台必须重算 todo 续跑（相册页生命周期链）。
/// 录制型 fake notifier：首帧 postFrame 与 resumed 各一次 runIfNeeded，
/// 断言二者计数差，且不会误触发 reenrich/reface。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _RecordingPipeline extends PipelineController {
  int runCount = 0;

  @override
  Future<bool> runIfNeeded({bool force = false}) async {
    runCount++;
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('didChangeAppLifecycleState(resumed) 触发 runIfNeeded',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final logs = <String>[];
    final origPrint = debugPrint;
    debugPrint = (msg, {int? wrapWidth}) {
      logs.add(msg ?? '');
      origPrint(msg, wrapWidth: wrapWidth);
    };
    final pipeline = _RecordingPipeline();
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(
        () => FakePermissionController(),
      ),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    // 首帧 postFrameCallback 先跑一次（既有行为）。
    await tester.pump();
    final before = pipeline.runCount;
    expect(before, greaterThanOrEqualTo(1),
        reason: '首帧自动增量入口仍在');

    // 模拟回到前台：WidgetsBindingObserver 由 AlbumPage 注册。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final paused = pipeline.runCount;
    expect(paused, before, reason: '非 resumed 态不得触发管线');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(pipeline.runCount, paused + 1,
        reason: 'resumed 必须新增一次 runIfNeeded（重算 todo 续跑）');
    final resumeLog = logs.where((m) => m.startsWith('[lifecycle] resumed '));
    expect(resumeLog, hasLength(1),
        reason: 'resumed 必须恰好落一行生命周期快照日志');
    final st = container.read(ingestControllerProvider);
    expect(resumeLog.single,
        '[lifecycle] resumed phase=${st.phase} syncing=${st.syncing} '
        'interrupted=${st.interrupted} hasLibrary=${st.hasLibrary}',
        reason: '日志快照必须来自当前 IngestState 真值，而非写死文案');
    expect(logs.any((m) => m == '[lifecycle] observe added mounted=true'), isTrue,
        reason: 'observer 注册必须留痕');
    debugPrint = origPrint; // 框架 invariant 要求测试体结束前还原
  });

  testWidgets('didHaveMemoryPressure 落日志且不抛', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final logs = <String>[];
    final origPrint = debugPrint;
    debugPrint = (msg, {int? wrapWidth}) {
      logs.add(msg ?? '');
      origPrint(msg, wrapWidth: wrapWidth);
    };
    final pipeline = _RecordingPipeline();
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(
        () => FakePermissionController(),
      ),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();

    tester.binding.handleMemoryPressure();
    await tester.pump();

    expect(logs.where((m) => m == '[lifecycle] memoryPressure'), hasLength(1),
        reason: '内存压力必须落一行日志，供 OEM 生命周期诊断');
    final before = pipeline.runCount;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(logs.where((m) => m == '[lifecycle] paused'), hasLength(1),
        reason: 'paused 必须落一行日志');
    expect(pipeline.runCount, before, reason: '内存压力与暂停不得触发管线');
    debugPrint = origPrint; // 框架 invariant 要求测试体结束前还原
  });

  testWidgets('管线 error 相位渲染失败条（T10/E34），重试走 runIfNeeded',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final pipeline = _RecordingPipeline();
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(
        () => FakePermissionController(),
      ),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();

    // 预置 error 相位（模拟整轮失败后的残态）。
    container.read(pipelineControllerProvider.notifier).state =
        const PipelineState(
      phase: PipelinePhase.error,
      stage: 'ocr',
      pending: 3,
      error: 'boom',
    );
    await tester.pump();

    expect(find.text('文字识别失败'), findsOneWidget,
        reason: '失败条必须可见而非静默消失');
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(pipeline.runCount, greaterThanOrEqualTo(1),
        reason: '重试钮必须触发 runIfNeeded 续跑');
  });

  testWidgets('didChangeAppLifecycleState(detached) 只落一行日志（A7），不触发任何管线动作',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final pipeline = _RecordingPipeline();
    final logs = <String>[];
    final orig = debugPrint;
    debugPrint = (msg, {int? wrapWidth}) {
      logs.add(msg ?? '');
      orig(msg, wrapWidth: wrapWidth);
    };
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(
        () => FakePermissionController(),
      ),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();
    final before = pipeline.runCount;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    await tester.pump();
    debugPrint = orig; // 框架 invariant 要求测试体结束前还原

    expect(logs.any((m) => m.contains('[lifecycle] detached')), isTrue,
        reason: 'detached 必须留一行日志区分「引擎收尾」与「崩溃」');
    expect(pipeline.runCount, before,
        reason: 'detached 分支只记日志，不得触发管线（审计否决主动关库）');
  });

  testWidgets('appDatabaseProvider 失败 → 兜底屏（E25）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    // 真实 PipelineController 的 runIfNeeded 链在 DB error 态下会向测试 zone
    // 泄漏未处理异常（runIfNeeded 外层 catch 未接住，见 E25-report NOT DONE）；
    // 本测只验证相册页兜底屏，管线链用录制型 fake 隔离（同文件既有 idiom）。
    final pipeline = _RecordingPipeline();
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(
        () => FakePermissionController(),
      ),
      pipelineControllerProvider.overrideWith(() => pipeline),
      appDatabaseProvider.overrideWith(
        (ref) => Future<AppDatabase>.error(
          DatabaseOpenException(Exception('corrupt'), '资料库打不开'),
        ),
      ),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();
    await tester.pump();

    expect(find.text('资料库打不开'), findsOneWidget,
        reason: '库打开失败必须出兜底屏而非永转圈');
    expect(find.text('重试'), findsOneWidget);
  });
}
