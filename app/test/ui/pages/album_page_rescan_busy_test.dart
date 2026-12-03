// 2026-11-21 用户定稿：顶栏刷新=增量入口；活动点=「有新照片可收」，忙碌时
// 隐藏；startFullScan 仅保留内部/首扫/调试路径。本文件锁这三条 AppBar 契约。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _FakeIngest extends IngestController {
  _FakeIngest(this.initialState, {List<String>? taps})
      : taps = taps ?? <String>[];

  final IngestState initialState;
  final List<String> taps;

  @override
  IngestState build() => initialState;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {
    taps.add('full');
  }

  @override
  void runIncrementalNow() {
    taps.add('incremental');
  }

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<List<String>> pumpPage(
    WidgetTester tester, {
    required IngestState ingest,
    PipelineState pipeline = const PipelineState(),
  }) async {
    final taps = <String>[];
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(
          () => _FakeIngest(ingest, taps: taps)),
      pipelineControllerProvider.overrideWith(() => _FakePipeline(pipeline)),
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();
    return taps;
  }

  testWidgets('忙碌：管线运行且摄入空闲 → 刷新禁用、无「可收」点', (tester) async {
    await pumpPage(
      tester,
      ingest: const IngestState(
          reconciled: true, hasLibrary: true, incrementHint: true),
      pipeline: const PipelineState(phase: PipelinePhase.running),
    );

    final button = find.ancestor(
      of: find.byTooltip('正在处理…'),
      matching: find.byType(IconButton),
    );
    expect(button, findsOneWidget,
        reason: '忙碌态 tooltip 必须明确告诉用户正在处理');
    expect(tester.widget<IconButton>(button).onPressed, isNull,
        reason: '管线运行中顶栏刷新钮必须禁用');
    expect(find.descendant(of: button, matching: find.byType(Badge)),
        findsNothing,
        reason: '活动点是「有新照片可收」，忙碌中必须隐藏');
    expect(find.byTooltip('扫描新照片'), findsNothing);
    expect(find.byTooltip('全量重扫'), findsNothing);
  });

  testWidgets('有新照片可收：空闲 → 活动点可见，点击走增量', (tester) async {
    final taps = await pumpPage(
      tester,
      ingest: const IngestState(
          reconciled: true, hasLibrary: true, incrementHint: true),
    );

    final button = find.ancestor(
      of: find.byTooltip('扫描新照片'),
      matching: find.byType(IconButton),
    );
    expect(button, findsOneWidget);
    expect(tester.widget<IconButton>(button).onPressed, isNotNull);
    expect(find.descendant(of: button, matching: find.byType(Badge)),
        findsOneWidget,
        reason: '空闲且有新照片信号时必须显示可收活动点');
    await tester.testerTap(button);
    expect(taps, ['incremental'],
        reason: '顶栏刷新只能触发增量，不得再发全量重扫');
  });

  testWidgets('空闲：无新照片 → 刷新可用且无活动点', (tester) async {
    final taps = await pumpPage(
      tester,
      ingest: const IngestState(reconciled: true, hasLibrary: true),
    );

    final button = find.ancestor(
      of: find.byTooltip('扫描新照片'),
      matching: find.byType(IconButton),
    );
    expect(button, findsOneWidget);
    expect(tester.widget<IconButton>(button).onPressed, isNotNull);
    expect(find.descendant(of: button, matching: find.byType(Badge)),
        findsNothing,
        reason: '无新照片信号时不得显示活动点');
    await tester.testerTap(button);
    expect(taps, ['incremental']);
  });
}

extension _TesterTap on WidgetTester {
  Future<void> testerTap(Finder finder) async {
    await tap(finder);
    await pump();
  }
}
