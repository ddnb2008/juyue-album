import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import '../../agent/scripted_agent_channel.dart' as scripted;
import '../../helpers/ui_kit.dart' show FakePermissionController;

class _FakeIngest extends IngestController {
  _FakeIngest(this.initialState);

  final IngestState initialState;

  @override
  IngestState build() => initialState;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {}

  @override
  void runIncrementalNow() {}

  @override
  void ensureAutoSync() {}
}

class _FakePipeline extends PipelineController {
  _FakePipeline(this.initialState);

  final PipelineState initialState;

  @override
  PipelineState build() => initialState;

  @override
  Future<bool> runIfNeeded({bool force = false}) async => false;
}

class _TestShell extends ConsumerStatefulWidget {
  const _TestShell({this.nowClock});

  final DateTime Function()? nowClock;

  @override
  ConsumerState<_TestShell> createState() => _TestShellState();
}

class _TestShellState extends ConsumerState<_TestShell> {
  DateTime? _lastBackPress;
  static const Duration _exitWindow = Duration(seconds: 2);
  static const MethodChannel _taskChannel = MethodChannel('app/task');

  bool _isLibraryBusy() {
    final ingest = ref.watch(ingestControllerProvider);
    final pipeline = ref.watch(pipelineControllerProvider);
    return ingest.phase == IngestPhase.scanning ||
        ingest.syncing ||
        pipeline.phase == PipelinePhase.running ||
        !ingest.reconciled;
  }

  Future<void> _moveTaskToBack() async {
    try {
      await _taskChannel.invokeMethod('moveTaskToBack');
    } on PlatformException {
      _showExitPrompt();
    }
  }

  void _showExitPrompt() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('再按一次退出'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _exitApp() async {
    await SystemNavigator.pop();
  }

  Future<bool> _onPopInvokedWithResult<T>(bool didPop, T? result) async {
    if (didPop) return true;

    if (ref.read(assistantControllerProvider).busy) {
      ref.read(assistantControllerProvider.notifier).cancelRound();
      return false;
    }
    final busy = _isLibraryBusy();
    if (busy) {
      await _moveTaskToBack();
      return false;
    }
    
    final now = (widget.nowClock ?? DateTime.now)();
    if (_lastBackPress == null || now.difference(_lastBackPress!) > _exitWindow) {
      _showExitPrompt();
      _lastBackPress = now;
      return false;
    }
    
    await _exitApp();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: _onPopInvokedWithResult,
      child: const Scaffold(
        body: Center(child: Text('Test Shell')),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> methodCalls;
  late bool exitInvoked;

  setUp(() {
    methodCalls = [];
    exitInvoked = false;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      methodCalls.add(call);
      if (call.method == 'SystemNavigator.pop') {
        exitInvoked = true;
      }
      return null;
    });

    const taskChannel = MethodChannel('app/task');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(taskChannel, (call) async {
      methodCalls.add(call);
      if (call.method == 'moveTaskToBack') {
        return true;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    const taskChannel = MethodChannel('app/task');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(taskChannel, null);
  });

  Future<void> pumpShell(
    WidgetTester tester, {
    required IngestState ingest,
    PipelineState pipeline = const PipelineState(),
    DateTime Function()? nowClock,
  }) async {
    final assistantDb = AppDatabase.openAt(
        File('${Directory.systemTemp.createTempSync('home_shell_back_db').path}${Platform.pathSeparator}album.db'));
    addTearDown(assistantDb.close);
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(assistantDb,
              scripted.ScriptedAgentChannel(batches: const []))),
      ingestControllerProvider.overrideWith(() => _FakeIngest(ingest)),
      pipelineControllerProvider.overrideWith(() => _FakePipeline(pipeline)),
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: _TestShell(nowClock: nowClock),
      ),
    ));
    await tester.pump();
  }

  testWidgets('非忙碌：单次返回显示提示，不退出', (tester) async {
    await pumpShell(
      tester,
      ingest: const IngestState(reconciled: true, hasLibrary: true),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(find.text('再按一次退出'), findsOneWidget);
    expect(exitInvoked, isFalse, reason: '单次返回不得退出');
  });

  testWidgets('非忙碌：2s 内双返退出', (tester) async {
    var fakeTime = DateTime(2026, 11, 21, 10, 0, 0);
    await pumpShell(
      tester,
      ingest: const IngestState(reconciled: true, hasLibrary: true),
      nowClock: () => fakeTime,
    );

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('再按一次退出'), findsOneWidget);
    expect(exitInvoked, isFalse);

    fakeTime = fakeTime.add(const Duration(seconds: 1));
    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(exitInvoked, isTrue, reason: '2s 内双返必须退出');
  });

  testWidgets('非忙碌：窗口过期后重置', (tester) async {
    var fakeTime = DateTime(2026, 11, 21, 10, 0, 0);
    await pumpShell(
      tester,
      ingest: const IngestState(reconciled: true, hasLibrary: true),
      nowClock: () => fakeTime,
    );

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('再按一次退出'), findsOneWidget);

    fakeTime = fakeTime.add(const Duration(seconds: 3));
    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(find.text('再按一次退出'), findsOneWidget);
    expect(exitInvoked, isFalse, reason: '窗口过期后应重置状态');
  });

  testWidgets('忙碌：返回收后台，无提示无退出', (tester) async {
    await pumpShell(
      tester,
      ingest: const IngestState(
        phase: IngestPhase.scanning,
        reconciled: true,
        hasLibrary: true,
      ),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    final moveCall = methodCalls.where((c) => c.method == 'moveTaskToBack');
    expect(moveCall, isNotEmpty, reason: '忙碌态必须调 moveTaskToBack');
    expect(find.text('再按一次退出'), findsNothing, reason: '忙碌态不得显示退出提示');
    expect(exitInvoked, isFalse, reason: '忙碌态不得退出');
  });

  testWidgets('忙碌：管线运行中返回收后台', (tester) async {
    await pumpShell(
      tester,
      ingest: const IngestState(reconciled: true, hasLibrary: true),
      pipeline: const PipelineState(phase: PipelinePhase.running),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    final moveCall = methodCalls.where((c) => c.method == 'moveTaskToBack');
    expect(moveCall, isNotEmpty);
    expect(find.text('再按一次退出'), findsNothing);
    expect(exitInvoked, isFalse);
  });

  testWidgets('忙碌：syncing 状态返回收后台', (tester) async {
    await pumpShell(
      tester,
      ingest: const IngestState(
        syncing: true,
        reconciled: true,
        hasLibrary: true,
      ),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    final moveCall = methodCalls.where((c) => c.method == 'moveTaskToBack');
    expect(moveCall, isNotEmpty);
    expect(find.text('再按一次退出'), findsNothing);
    expect(exitInvoked, isFalse);
  });

  testWidgets('忙碌：未对账状态返回收后台', (tester) async {
    await pumpShell(
      tester,
      ingest: const IngestState(
        reconciled: false,
        hasLibrary: true,
      ),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    final moveCall = methodCalls.where((c) => c.method == 'moveTaskToBack');
    expect(moveCall, isNotEmpty);
    expect(find.text('再按一次退出'), findsNothing);
    expect(exitInvoked, isFalse);
  });

  testWidgets('moveTaskToBack 失败降级为显示提示', (tester) async {
    const taskChannel = MethodChannel('app/task');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(taskChannel, (call) async {
      methodCalls.add(call);
      if (call.method == 'moveTaskToBack') {
        throw PlatformException(code: 'ERROR', message: 'Channel failed');
      }
      return null;
    });

    await pumpShell(
      tester,
      ingest: const IngestState(
        phase: IngestPhase.scanning,
        reconciled: true,
        hasLibrary: true,
      ),
    );

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('再按一次退出'), findsOneWidget,
        reason: '通道失败应降级为显示提示');
    expect(exitInvoked, isFalse);
  });

  testWidgets('assistant busy：首次返回调用 cancelRound、无退出提示无收后台', (tester) async {
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith((ref) => AssistantController.forTest(
          _testAssistantDb(), scripted.ScriptedAgentChannel(batches: const []))),
      ingestControllerProvider.overrideWith(
          () => _FakeIngest(const IngestState(reconciled: true, hasLibrary: true))),
      pipelineControllerProvider.overrideWith(() => _FakePipeline(const PipelineState())),
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
    ]);
    addTearDown(container.dispose);
    final sub = container.listen(assistantControllerProvider, (_, _) {});
    addTearDown(sub.close);
    container.read(assistantControllerProvider.notifier).debugSetBusy(true);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: _TestShell()),
    ));
    await tester.pump();

    await tester.binding.handlePopRoute();
    await tester.pump();

    final notifier = container.read(assistantControllerProvider.notifier);
    expect(notifier.debugCancelRoundCalls, 1,
        reason: '助手忙时一次返回即停本轮');
    expect(find.text('再按一次退出'), findsNothing);
    expect(methodCalls.where((c) => c.method == 'moveTaskToBack'), isEmpty);
    expect(exitInvoked, isFalse);
  });

  test('源码锁：生产 shell 先读 assistant busy 再收后台', () {
    final src = File('lib/ui/pages/home_shell.dart').readAsStringSync();
    final assistantAt = src.indexOf('assistantControllerProvider');
    final backAt = src.indexOf('_moveTaskToBack()');
    final libraryAt = src.indexOf('_isLibraryBusy()');
    expect(assistantAt, greaterThanOrEqualTo(0));
    expect(backAt, greaterThan(assistantAt),
        reason: '读助手 busy 必须在收后台之前');
    expect(libraryAt, greaterThan(assistantAt),
        reason: '助手分支必须先于库忙碌分支');
  });
}

AppDatabase _testAssistantDb() {
  final dir = Directory.systemTemp.createTempSync('home_shell_cancel_db');
  return AppDatabase.openAt(
      File('${dir.path}${Platform.pathSeparator}album.db'));
}
