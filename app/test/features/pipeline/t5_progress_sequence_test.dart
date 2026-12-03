// T5（P2-4）③：跨控制器组合断言——pipelineStageProgressProvider 对同一
// enrich 运行态按模拟序列连续输出固定分母进度，分子单调不降、分母恒定、
// 越界饱和（(6,10)→(9,10)→(10,10)→(10,10)）。T3a controller 级与
// T3b 静态多容器数学序列之外的「单一容器状态推进」互补锁。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

class _FakePipeline extends PipelineController {
  @override
  PipelineState build() =>
      const PipelineState(phase: PipelinePhase.running, stage: 'enrich');
}

class _FakeEnrich extends EnrichController {
  @override
  EnrichState build() => const EnrichState(phase: EnrichPhase.running);
}

void main() {
  test('enrich 进度序列 (6,10)→(9,10)→(10,10)→(10,10) 单调且不越分母',
      () {
    final c = ProviderContainer(overrides: [
      pipelineControllerProvider.overrideWith(_FakePipeline.new),
      enrichControllerProvider.overrideWith(_FakeEnrich.new),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(enrichControllerProvider.notifier);

    final expected = <(int, int)>[(6, 10), (9, 10), (10, 10), (10, 10)];
    // 末位 done=10 使运行态分子 doneBase+done=16 越界，clamp 饱和到 10。
    final doneSeq = [0, 3, 7, 10];
    for (var i = 0; i < doneSeq.length; i++) {
      notifier.state = EnrichState(
        phase: EnrichPhase.running,
        doneBase: 6,
        totalAll: 10,
        done: doneSeq[i],
        total: 4,
      );
      final prog = c.read(pipelineStageProgressProvider);
      expect(prog, expected[i], reason: 'done=${doneSeq[i]}');
      if (i > 0) {
        expect(prog!.$1, greaterThanOrEqualTo(expected[i - 1].$1),
            reason: 'X 只增不减');
        expect(prog.$2, expected[i - 1].$2, reason: 'Y 恒为库内总数快照');
      }
    }
  });
}
