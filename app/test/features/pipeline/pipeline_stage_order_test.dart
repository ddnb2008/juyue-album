// B7''（CRACK-x3step）：「第 N/M 步」分母单真源 kPipelineStageOrder。
//
// 常量契约测试 + 源码防漂移锁（仿 t5_stage_slug_lock_test.dart 惯用法：
// 读 pipeline_controller.dart 剥注释后按 `_beginStage('…')` 出现序抓取）
// + widget 消费测试（naming=第 10/12 步；分母外 slug 无步数；
// ocrvec 已随 Plan C T1 退役出表）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';

class _FakeIngest extends IngestController {
  _FakeIngest(this.initial);
  final IngestState initial;
  @override
  IngestState build() => initial;
}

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

ProviderScope _pipelineBar(
  PipelineState pipeline, {
  (int, int)? prog = const (57, 547),
  EnrichState? enrich,
  IngestState ingest = const IngestState(phase: IngestPhase.idle),
}) =>
    ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(ingest)),
        pipelineControllerProvider.overrideWith(
            () => _FakePipeline(pipeline)),
        pipelineStageProgressProvider.overrideWith((ref) => prog),
        if (enrich != null)
          enrichControllerProvider.overrideWith(() => _FakeEnrich(enrich)),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    );

void main() {
  test('kPipelineStageCount == 12（分母=主流程 slug 集实测）', () {
    expect(kPipelineStageCount, 12);
  });

  test('分母 == kPipelineStageOrder 列表长（单真源不自洽破裂）', () {
    expect(kPipelineStageCount, kPipelineStageOrder.length);
  });

  test('12 个主流程 slug 索引逐一断言（naming@10 → 第 10/12 步语义）', () {
    final expected = <String, int>{
      'dedup1': 0,
      'enrich': 1,
      'ocr': 2,
      'vectorize': 3,
      'dedup2': 4,
      'tags': 5,
      'carrier': 6,
      'cluster': 7,
      'modality': 8,
      'naming': 9,
      'events': 10,
      'evtidx': 11,
    };
    expected.forEach((slug, idx) {
      expect(pipelineStageIndex(slug), idx,
          reason: '$slug 应为第 ${idx + 1} 位（0 基 $idx）');
    });
    // naming 显示语义：0 基 9 → 「第 10/12 步」。
    final namingIdx = pipelineStageIndex('naming')!;
    expect('第 ${namingIdx + 1}/$kPipelineStageCount 步', '第 10/12 步');
  });

  test('分母外 slug（recluster/face/reenrich）→ null 无步数', () {
    expect(pipelineStageIndex('recluster'), isNull);
    expect(pipelineStageIndex('face'), isNull);
    expect(pipelineStageIndex('reenrich'), isNull);
  });

  test('未知 slug 与空串 → null', () {
    expect(pipelineStageIndex('totally_unknown'), isNull);
    expect(pipelineStageIndex(''), isNull);
  });

  test('order 表不含 face/recluster（分母外阶段不入表）', () {
    expect(kPipelineStageOrder, isNot(contains('face')));
    expect(kPipelineStageOrder, isNot(contains('recluster')));
    expect(kPipelineStageOrder, isNot(contains('reenrich')));
  });

  test('主流程 slug 全部有中文标签（有步数必有名）', () {
    for (final slug in kPipelineStageOrder) {
      expect(pipelineStageLabel(slug), isNotNull,
          reason: '$slug 在步序表却缺中文标签');
    }
  });

  test('源契约锁①：_beginStage 去重 slug 集合 == kPipelineStageOrder 集合', () {
    final source =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    final slugs = <String>{};
    for (final raw in source.split('\n')) {
      final trimmed = raw.trimLeft();
      if (trimmed.startsWith('//')) continue;
      final line = raw.replaceFirst(RegExp(r'\s*//.*$'), '');
      for (final m in RegExp(r"_beginStage\('([^']*)'\)").allMatches(line)) {
        final slug = m.group(1)!;
        if (slug.isNotEmpty) slugs.add(slug);
      }
    }
    expect(slugs.length, kPipelineStageOrder.length,
        reason: '加阶段不改表（或改表不加写点）=本锁红，两处必须同步');
    expect(slugs, equals(kPipelineStageOrder.toSet()));
  });

  test('源契约锁②：_beginStage 首达顺序 == kPipelineStageOrder 顺序（naming@11）', () {
    final source =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    final seen = <String>[];
    for (final raw in source.split('\n')) {
      final trimmed = raw.trimLeft();
      if (trimmed.startsWith('//')) continue;
      final line = raw.replaceFirst(RegExp(r'\s*//.*$'), '');
      for (final m in RegExp(r"_beginStage\('([^']*)'\)").allMatches(line)) {
        final slug = m.group(1)!;
        if (slug.isNotEmpty && !seen.contains(slug)) seen.add(slug);
      }
    }
    expect(seen, kPipelineStageOrder,
        reason: '首达顺序=生产主链顺序；naming 须保持第 10 位');
    expect(seen.indexOf('naming'), 9);
  });

  testWidgets('naming 运行中：顶栏文案含「第 10/12 步」', (tester) async {
    await tester.pumpWidget(_pipelineBar(const PipelineState(
        phase: PipelinePhase.running, stage: 'naming', pending: 3)));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 10/12 步'), findsOneWidget);
  });

  testWidgets('分母外 slug（recluster）：文案不含步数', (tester) async {
    await tester.pumpWidget(_pipelineBar(const PipelineState(
        phase: PipelinePhase.running, stage: 'recluster', pending: 3)));
    await tester.pumpAndSettle();
    expect(find.textContaining('步'), findsNothing);
  });
}
