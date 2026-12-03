/// T5（2026-11-21）：扫描中在失败条点重试 → 排队不并发 → 扫完自动跑一次。
/// gate 判据/controller 执行链见 features/pipeline/scanbar_ingest_gate_test.dart。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _MutableIngest extends IngestController {
  @override
  IngestState build() => const IngestState(phase: IngestPhase.scanning);

  void finish() =>
      state = const IngestState(phase: IngestPhase.done, hasLibrary: true);
}

/// 录制 force 次数：真实 controller 的 force 会把连败计数清零，
/// 此处只关心「排队的那一次 force 恰好执行一次」。
class _RecordingPipeline extends PipelineController {
  int forced = 0;
  int auto = 0;
  final PipelineState _initial = const PipelineState();

  @override
  PipelineState build() => _initial;

  void showError() => state = const PipelineState(
      phase: PipelinePhase.error, stage: 'ocr', error: 'boom');

  @override
  Future<ManualRetryOutcome> requestManualRetry() async {
    if (PipelineController.retryNeedsQueue(ref.read(ingestControllerProvider))) {
      if (!state.retryQueued) state = state.copyWith(retryQueued: true);
      return ManualRetryOutcome.queued;
    }
    forced++;
    return ManualRetryOutcome.ran;
  }

  @override
  Future<bool> runAfterIngest() async {
    if (!state.retryQueued) {
      auto++;
      return false;
    }
    state = state.copyWith(retryQueued: false);
    forced++;
    return false;
  }

  @override
  Future<bool> runIfNeeded({bool force = false}) async {
    force ? forced++ : auto++;
    return false;
  }
}

void main() {
  testWidgets('扫描中重复点重试只排一次，扫完自动 force 一次', (tester) async {
    final ingest = _MutableIngest();
    final pipeline = _RecordingPipeline();
    final container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
      ingestControllerProvider.overrideWith(() => ingest),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();

    // 预置管线 error 相位 + 扫描中状态：失败条可见，重试钮出现。
    pipeline.showError();
    ingest.state = const IngestState(phase: IngestPhase.scanning);
    await tester.pump();

    expect(find.text('扫描结束后将自动重试'), findsNothing);
    // 失败条的 tap 在测试视口被网格遮挡（既有 album_page_resume_pipeline_test
    // 同款环境限制），直接调 onRetry 验证排队链；按钮-回调接线由横幅单测覆盖。
    final retry = tester.widget<TextButton>(find.widgetWithText(TextButton, '重试'));
    retry.onPressed!();
    await tester.pump();
    expect(pipeline.forced, 0, reason: '扫描中不得并发起跑');
    expect(pipeline.auto, greaterThanOrEqualTo(1)); // 首帧自动入口仍在
    final autoBeforeDone = pipeline.auto;
    expect(container.read(pipelineControllerProvider).retryQueued, isTrue,
        reason: '首次点重试须落下排队旗标与中文反馈');
    expect(find.text('扫描结束后将自动重试'), findsOneWidget);
    expect(find.text('已排队'), findsOneWidget);

    // 排队中按钮禁用，重复点不产生第二次排队或起跑。
    final queuedBtn = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '已排队'));
    expect(queuedBtn.onPressed, isNull);
    expect(pipeline.forced, 0, reason: '重复点保持单一排队，不起跑');

    // 扫描完成：done 监听消费排队，恰好一次 force。
    ingest.finish();
    await tester.pump();
    await tester.pump();
    expect(pipeline.forced, 1, reason: '扫完必须自动跑一次排队重试');
    expect(container.read(pipelineControllerProvider).retryQueued, isFalse);
    expect(pipeline.auto, autoBeforeDone,
        reason: '排队消费不能额外叠加一次普通自动触发');

    // 再次 done（幂等事件）不重复 force。
    ingest.state = const IngestState(phase: IngestPhase.idle);
    ingest.finish();
    await tester.pump();
    expect(pipeline.forced, 1, reason: '重复 done 不双跑排队重试');
  });
}
