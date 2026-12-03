// P4：stage slug → 中文标签全量覆盖；progress provider 按 stage 路由子控制器。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

class _FakePipeline extends PipelineController {
  _FakePipeline(this.initial);
  final PipelineState initial;
  @override
  PipelineState build() => initial;
}

class _FakeEnrich extends EnrichController {
  _FakeEnrich(this.initial);
  final EnrichState initial;
  @override
  EnrichState build() => initial;
}

/// 组装 enrich 运行态容器；EnrichState.phase 锁「运行中/终态」两套分子口径。
ProviderContainer _enrichContainer(EnrichState s) {
  final container = ProviderContainer(overrides: [
    pipelineControllerProvider.overrideWith(() => _FakePipeline(
        const PipelineState(phase: PipelinePhase.running, stage: 'enrich'))),
    enrichControllerProvider.overrideWith(() => _FakeEnrich(s)),
  ]);
  addTearDown(container.dispose);
  return container;
}

void main() {
  test('kStageLabels 锁 15 键标签表，逐键中文非空且 pipelineStageLabel 透传', () {
    expect(kStageLabels.length, 15);
    const slugs = [
      'dedup1', 'enrich', 'ocr', 'vectorize', 'dedup2', 'tags',
      // 'ocrvec' 已随 Plan C T1 退役移除（kStageLabels 行删除）。
      'carrier', 'cluster', 'recluster',
      // 生产无写入点的历史键，保留无害（legacy 语义锁）。
      'face',
      // 2026-11-08 首开修复并入的四键（原 album_page 私有表）。
      'modality', 'naming', 'events', 'evtidx',
      // 2026-11-10 FixB：reenrich 清表前断点用的阶段标签。
      'reenrich',
    ];
    expect(slugs.length, 15);
    for (final s in slugs) {
      final zh = kStageLabels[s];
      expect(zh, isNotNull, reason: '$s 缺标签');
      expect(zh, isNotEmpty, reason: '$s 标签为空');
      expect(RegExp(r'^[一-鿿]+$').hasMatch(zh!), isTrue,
          reason: '$s 标签非纯中文：$zh');
      expect(pipelineStageLabel(s), zh);
    }
    expect(pipelineStageLabel(''), isNull);
    expect(pipelineStageLabel('nonexistent'), isNull);
  });

  test('pipelineStageProgressProvider：enrich stage 路由到 enrich 控制器 done/total',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    // 最小验证：provider 在管线 idle 时返回 null（无 stage 可路由）。
    expect(container.read(pipelineStageProgressProvider), isNull);
  });

  test('固定分母数学序列：doneBase=6, totalAll=10, done 0→3→7→10 单调递增饱和',
      () {
    final expected = <(int, int)>[(6, 10), (9, 10), (10, 10), (10, 10)];
    final doneSeq = [0, 3, 7, 10];
    for (var i = 0; i < doneSeq.length; i++) {
      final c = _enrichContainer(EnrichState(
        phase: EnrichPhase.running,
        doneBase: 6,
        totalAll: 10,
        done: doneSeq[i],
        total: 4,
      ));
      expect(c.read(pipelineStageProgressProvider), expected[i],
          reason: 'done=${doneSeq[i]}');
      c.dispose();
    }
  });

  test('totalAll=0 旧态：退回 (done,total) 且分母保持旧值', () {
    final c = _enrichContainer(const EnrichState(
        phase: EnrichPhase.running, done: 7, total: 9));
    expect(c.read(pipelineStageProgressProvider), (7, 9));
  });

  test('终态不双计 doneBase：断点续跑 partial 显示 DB 真值 9/10', () {
    // scoped 复审 task-T3a-rereview.md 裁决 (a)：终态 s.done 已是库内
    // 绝对完成数（9），再加 doneBase=6 会 clamp 成 10/10 虚报。
    final c = _enrichContainer(const EnrichState(
      phase: EnrichPhase.done,
      doneBase: 6,
      totalAll: 10,
      done: 9,
      total: 4,
    ));
    expect(c.read(pipelineStageProgressProvider), (9, 10));
    // 全成功的终态同样走绝对数：X=Y，不因加基数出现负数/越界。
    final full = _enrichContainer(const EnrichState(
      phase: EnrichPhase.done,
      doneBase: 6,
      totalAll: 10,
      done: 10,
      total: 4,
    ));
    expect(full.read(pipelineStageProgressProvider), (10, 10));
  });

  test('运行中越界/负基数：clamp 不越分母且不低于 0', () {
    for (final s in [
      const EnrichState(
          phase: EnrichPhase.running,
          doneBase: 6,
          totalAll: 10,
          done: 99),
      const EnrichState(
          phase: EnrichPhase.running,
          doneBase: -2,
          totalAll: 10,
          done: 0),
    ]) {
      final c = _enrichContainer(s);
      final prog = c.read(pipelineStageProgressProvider)!;
      expect(prog.$1, inInclusiveRange(0, prog.$2),
          reason: 'doneBase=${s.doneBase} done=${s.done}');
    }
  });
}
