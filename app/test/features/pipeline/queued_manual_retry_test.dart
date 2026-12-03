/// T5（2026-11-21）：扫描中手动重试排队——纯 gate 判据 + 横幅反馈文案。
/// runIfNeeded 的扫描/同步互斥与排队执行锁见 scanbar_ingest_gate_test.dart。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/widgets/pipeline_banner.dart';

void main() {
  group('T5 gate 判据：只挡扫描/同步态', () {
    test('scanning → 需排队', () {
      expect(
          PipelineController.retryNeedsQueue(
              const IngestState(phase: IngestPhase.scanning)),
          isTrue);
    });
    test('syncing（非 scanning 相位）→ 需排队', () {
      expect(
          PipelineController.retryNeedsQueue(
              const IngestState(phase: IngestPhase.done, syncing: true)),
          isTrue);
    });
    for (final phase in [
      IngestPhase.idle,
      IngestPhase.done,
      IngestPhase.error,
    ]) {
      test('$phase 且未同步 → 不排队（行为不变）', () {
        expect(
            PipelineController.retryNeedsQueue(
                IngestState(phase: phase)),
            isFalse);
      });
    }
  });

  testWidgets('排队反馈：显示「扫描结束后将自动重试」，重复点按钮禁用',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'ocr',
          retryQueued: true,
          onRetry: () => throw StateError('排队中不得再点'),
        ),
      ),
    ));
    expect(find.text('扫描结束后将自动重试'), findsOneWidget);
    expect(find.text('已排队'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    final button = tester.widget<TextButton>(find.byType(TextButton));
    expect(button.onPressed, isNull, reason: '排队中按钮禁用，防双跑');
  });

  testWidgets('未排队：原文案与可点重试保持不变', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'ocr',
          error: '已暂停：充电并连接 Wi-Fi 后自动继续',
          onRetry: () => taps++,
        ),
      ),
    ));
    expect(find.text('扫描结束后将自动重试'), findsNothing);
    expect(find.text('文字识别失败'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(taps, 1);
  });
}
