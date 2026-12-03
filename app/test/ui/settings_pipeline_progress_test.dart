// P4：设置页增量管线行——中文 stage 标签 + done/total + ETA + 进度条。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';

class _FakePipelineNotifier extends PipelineController {
  _FakePipelineNotifier(this.initial);
  final PipelineState initial;
  @override
  PipelineState build() => initial;
}

class _FakeEnrichNotifier extends EnrichController {
  _FakeEnrichNotifier(this.initial);
  final EnrichState initial;
  @override
  EnrichState build() => initial;
}

void main() {
  testWidgets('运行中显示中文标签与计数，done>=20 时附 ETA', (tester) async {
    // S9（对抗审查，2026-11-10）：本段起点必须与管线起点拉开距离，否则
    // 「用本段起点」与「用管线起点」算出的 ETA 相同，回退 S9 测试照样绿
    // （复审指出的空洞）。取管线起点 3600s 前、enrich 段起点 60s 前：
    //   修后 = 60s / 57 本轮done × (547-57) 剩余 ≈ 516s → 「约剩 9 分钟」
    //   回退 = 3600s / 57 库内累计 × 490 剩余 ≈ 30947s → 「约剩 516 分钟」
    // 两端文案差一个数量级，断言精确到「9 分钟」才能真正锁住。
    final now = DateTime.now().millisecondsSinceEpoch;
    final pipelineStartedAt = now - 3600000;
    final stageStartedAt = now - 60000;
    final enrichFake = _FakeEnrichNotifier(EnrichState(
      phase: EnrichPhase.running,
      done: 57,
      totalAll: 547,
      stageStartedAtMs: stageStartedAt,
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        pipelineControllerProvider.overrideWith(
            () => _FakePipelineNotifier(PipelineState(
                  phase: PipelinePhase.running,
                  stage: 'enrich',
                  pending: 3,
                  startedAt: pipelineStartedAt,
                ))),
        pipelineStageProgressProvider.overrideWith((ref) => const (57, 547)),
        enrichControllerProvider.overrideWith(() => enrichFake),
      ],
      child: const MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();

    // Scroll down until we find the developer section
    await tester.scrollUntilVisible(
      find.text('增量管线'),
      300,
      scrollable: find.byType(Scrollable).first,
    );

    // U16（2026-11-14）flaky 稳定化：_etaText 在 widget build 时刻读
    // DateTime.now()，而 fixture 的 stageStartedAt 在 pumpWidget 前捕获——
    // 滚动整段的墙钟漂移（满载并发下可达秒级）会把 elapsed 挤过「9 分钟」
    // 上限边界（57/547 口径下容差仅 ≈2.9s）→ 满载假红。滚动到位后重捕获
    // 时钟刷新假件 state，让速率起点与实际 build 时刻重新配对（同步化，
    // 非 margin 放宽）：此后的漂移只剩一次 pump 的毫秒级。done/totalAll 与
    // 进度对不动（'57/547' 标签与剩余量口径不变），断言一字不改。
    enrichFake.state =
        enrichFake.state.copyWith(stageStartedAtMs:
            DateTime.now().millisecondsSinceEpoch - 60000);
    await tester.pump();

    final titleFinder = find.text('增量管线');
    final pipelineTile = find.ancestor(of: titleFinder, matching: find.byType(ListTile));

    // Within the ListTile's subtitle Column, check the text
    expect(find.descendant(of: pipelineTile, matching: find.text('运行中：智能识别 57/547')), findsOneWidget);
    // ETA 用本段速率：≈9 分钟（回退成管线级起点则是 ≈516 分钟，差一个量级）
    expect(
        find.descendant(
            of: pipelineTile, matching: find.textContaining('约剩 9 分钟')),
        findsOneWidget,
        reason: 'ETA 必须用 enrich 本段起点与本轮 done 计算，不得回退到管线级起点');
    expect(find.descendant(of: pipelineTile, matching: find.byType(LinearProgressIndicator)), findsOneWidget);
  });

  testWidgets('idle 无进度条，标签回退中文兜底', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        pipelineControllerProvider.overrideWith(
            () => _FakePipelineNotifier(const PipelineState(
                  phase: PipelinePhase.idle,
                  stage: '',
                  pending: 0,
                ))),
        pipelineStageProgressProvider.overrideWith((ref) => null),
      ],
      child: const MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();

    // Scroll down until we find the developer section
    await tester.scrollUntilVisible(
      find.text('增量管线'),
      300,
      scrollable: find.byType(Scrollable).first,
    );

    final titleFinder = find.text('增量管线');
    final pipelineTile = find.ancestor(of: titleFinder, matching: find.byType(ListTile));

    expect(find.descendant(of: pipelineTile, matching: find.text('空闲')), findsOneWidget);
    expect(find.descendant(of: pipelineTile, matching: find.byType(LinearProgressIndicator)), findsNothing);
  });
}
