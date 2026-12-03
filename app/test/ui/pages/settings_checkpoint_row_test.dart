// T5：设置页「上次整理未完成」断点行——有断点且管线非 running 才出现，
// 中断 stage 显示中文标签；running 或无断点一律不出现（无空行无占位）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';

class _FakePipelineNotifier extends PipelineController {
  _FakePipelineNotifier(this.initial);
  final PipelineState initial;
  @override
  PipelineState build() => initial;
}

const String _checkpointJson =
    '{"stage":"enrich","startedAt":1,"runId":2}';

Future<void> _pumpSettings(
  WidgetTester tester, {
  required Map<String, Object> prefsSeed,
  required PipelineState pipelineState,
}) async {
  SharedPreferences.setMockInitialValues(prefsSeed);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      pipelineControllerProvider
          .overrideWith(() => _FakePipelineNotifier(pipelineState)),
      pipelineStageProgressProvider.overrideWith((ref) => null),
    ],
    child: const MaterialApp(home: SettingsPage()),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('有断点且空闲 → 行出现，中断 stage 显示中文标签', (tester) async {
    await _pumpSettings(
      tester,
      prefsSeed: {'pipeline_stage_checkpoint': _checkpointJson},
      pipelineState: const PipelineState(phase: PipelinePhase.idle),
    );

    // 断点行在「开发者」分组增量管线行下方，滚到可见。
    await tester.scrollUntilVisible(
      find.text('上次整理未完成'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.text('上次整理未完成'), findsOneWidget,
        reason: '有断点必须出「上次整理未完成」行');
    expect(find.text('中断在：智能识别'), findsOneWidget,
        reason: "stage 'enrich' 必须映射为中文标签「智能识别」");
    expect(find.text('继续整理'), findsOneWidget, reason: '续跑入口必须可见');
  });

  testWidgets('无断点 → 行完全不渲染', (tester) async {
    await _pumpSettings(
      tester,
      prefsSeed: {},
      pipelineState: const PipelineState(phase: PipelinePhase.idle),
    );

    // 滚到增量管线行确认已到达目标分组，再断言断点行不存在。
    await tester.scrollUntilVisible(
      find.text('增量管线'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.text('上次整理未完成'), findsNothing,
        reason: '无断点不得渲染空行或占位');
    expect(find.text('继续整理'), findsNothing);
  });

  testWidgets('管线运行中 → 行不出现（有断点也藏）', (tester) async {
    await _pumpSettings(
      tester,
      prefsSeed: {'pipeline_stage_checkpoint': _checkpointJson},
      pipelineState: const PipelineState(
        phase: PipelinePhase.running,
        stage: 'cluster',
      ),
    );

    await tester.scrollUntilVisible(
      find.text('增量管线'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.text('上次整理未完成'), findsNothing,
        reason: '管线正在跑时断点行必须让位，避免与运行中状态并存');
    expect(find.text('继续整理'), findsNothing);
  });
}
