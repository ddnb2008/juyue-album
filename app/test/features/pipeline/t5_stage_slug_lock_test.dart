// T5（P2-4）①：kStageLabels grep 锁——生产 stage 字面量 ⊆ 中文标签表。
//
// 只抽非空 `stage:'…'` 字面量（跳过空态、动态写入与 kStageLabels 声明区
// 本身）；勘误 §4 口径 = 13 个去重非空 slug + `''` 空态，标签表 15 键
// （含历史 'face'/'reenrich'；'ocrvec' 已随 Plan C T1 退役移除）。
// 新增 stage 忘配中文 = 本锁红。空态由
// test/ui/widgets/pipeline_banner_test.dart 单独断言（T2 已落）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

void main() {
  test('pipeline_controller 的 13 个非空 stage slug 全在 kStageLabels 中', () {
    final source =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();

    // 剥掉 kStageLabels 声明区：其中的 `'slug': '中文'` 不是阶段写入点。
    final declStart = source.indexOf('const Map<String, String> kStageLabels = {');
    final declEnd = source.indexOf('};', declStart) + 2;
    expect(declStart, greaterThanOrEqualTo(0), reason: 'kStageLabels 声明须存在');
    expect(declEnd, greaterThan(declStart), reason: 'kStageLabels 声明须完整');
    final body = source.substring(0, declStart) + source.substring(declEnd);

    // 逐行剔注释（行注释与本文件同款的行尾注释），只认非空单引号字面量；
    // `stage: state.stage` / `stage ?? this.stage` 等动态写入天然不匹配。
    // P2-T4：阶段进入改用 _beginStage('xxx')，需同时匹配两种模式。
    final slugs = <String>{};
    for (final raw in body.split('\n')) {
      final trimmed = raw.trimLeft();
      if (trimmed.startsWith('//')) continue;
      final line = raw.replaceFirst(RegExp(r'\s*//.*$'), '');
      // 旧模式：stage: 'xxx'（仅 error 路径的状态构造）
      for (final m in RegExp(r"stage:\s*'([^']*)'").allMatches(line)) {
        final slug = m.group(1)!;
        // 空态（noop 重置 / 终态）由 T2 的 banner fallback 测试单独断言。
        if (slug.isNotEmpty) slugs.add(slug);
      }
      // 新模式：_beginStage('xxx')（P2-T4 秒表统一入口）
      for (final m in RegExp(r"_beginStage\('([^']*)'\)").allMatches(line)) {
        final slug = m.group(1)!;
        if (slug.isNotEmpty) slugs.add(slug);
      }
    }

    expect(slugs.length, 13,
        reason: '勘误 §4：生产写入恰 13 个去重非空 slug（ocrvec 已退役）；'
            '新增/退役阶段须同步本锁与 kStageLabels');
    // 含 recluster（pre-flight 直赋，计划 T5 §1 点名）。
    expect(slugs, containsAll(<String>['recluster']));
    // Plan C T1：ocrvec 写点已删（stop-not-delete），slug 集不得复活。
    expect(slugs, isNot(contains('ocrvec')));
    for (final slug in slugs) {
      final zh = pipelineStageLabel(slug);
      expect(zh, isNotNull, reason: '$slug 缺中文标签（新增阶段忘配中文）');
      expect(zh, isNotEmpty, reason: '$slug 标签为空');
      expect(RegExp(r'^[一-鿿]+$').hasMatch(zh!), isTrue,
          reason: '$slug 标签非纯中文：$zh');
    }
  });
}
