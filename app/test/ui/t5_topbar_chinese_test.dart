// T5（P2-4）④：顶栏侧中文断言（实现归 T2、测试归 T5）。
//
// 仿 ingest_status_bar_test.dart 的 _FakePipeline / _FakeIngest 模式：
// recluster（无计数 stage）显示「智能整理中 · 全量重聚类」；未知 slug
// 走两处 `?? '整理'` 兜底出「智能整理中 · 整理」且零裸英文。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';

class _FakeIngest extends IngestController {
  @override
  IngestState build() => const IngestState(phase: IngestPhase.idle);
}

class _FakePipeline extends PipelineController {
  _FakePipeline(this.initial);
  final PipelineState initial;
  @override
  PipelineState build() => initial;
}

Widget _bar(String stage) => ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(_FakeIngest.new),
        pipelineControllerProvider.overrideWith(() => _FakePipeline(
            PipelineState(phase: PipelinePhase.running, stage: stage))),
        // 非计数 stage 的真实 provider 亦返 null；显式 override 只为隔离
        // 其他控制器（无平台通道）。
        pipelineStageProgressProvider.overrideWith((ref) => null),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    );

void main() {
  testWidgets('顶栏 stage=recluster（无计数）显示「智能整理中 · 全量重聚类」',
      (tester) async {
    await tester.pumpWidget(_bar('recluster'));
    await tester.pumpAndSettle();
    expect(find.text('智能整理中 · 全量重聚类'), findsOneWidget);
    expect(find.textContaining('recluster'), findsNothing);
  });

  testWidgets('顶栏未知 slug 兜底「智能整理中 · 整理」且无裸 slug',
      (tester) async {
    await tester.pumpWidget(_bar('mystery_slug'));
    await tester.pumpAndSettle();
    expect(find.text('智能整理中 · 整理'), findsOneWidget);
    expect(find.textContaining('mystery_slug'), findsNothing);
  });
}
