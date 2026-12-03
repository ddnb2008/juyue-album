/// T7 设置页「复制管线诊断」：纯文本四组字段/缺值「暂无」、点按剪贴板断言、
/// 最近错误环形截断 ≤5 且失败路径也落盘。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/db_kit.dart';

class _PipelineIdle extends PipelineController {
  @override
  PipelineState build() => const PipelineState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('① 纯函数输出四组字段；缺字段写「暂无」', () {
    final full = formatPipelineDiagnostics(
      durations: {'enrich': 12.34, 'evtidx': 0.5},
      checkpoint: {'stage': 'evtidx', 'failCount': 2},
      recentErrors: [
        {'stage': 'ocr', 'reason': '本段执行失败'}
      ],
      photos: 4900,
      clusters: 882,
      events: 31,
      mode: '云端',
    );
    expect(full, contains('档位：云端'));
    expect(full, contains('阶段耗时：enrich=12.3s evtidx=0.5s'));
    expect(full, contains('断点阶段：evtidx'));
    expect(full, contains('连续失败：2'));
    expect(full, contains('库内计数：照片 4900 / 簇 882 / 事件 31'));
    expect(full, contains('最近错误：ocr · 本段执行失败'));

    final empty = formatPipelineDiagnostics(
        photos: 0, clusters: 0, events: 0, mode: '暂无');
    for (final f in ['阶段耗时：暂无', '断点阶段：暂无', '连续失败：暂无', '最近错误：暂无']) {
      expect(empty, contains(f), reason: '缺字段必须有中文兜底而非空白');
    }
  });

  test('② 错误日志超过 5 条自动截断；失败路径也写入', () async {
    final db = tempDb();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    for (var i = 0; i < 7; i++) {
      notifier.recordFailureForTest('stage$i');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await notifier.readRecentErrors();
    expect(errors.length, 5);
    expect(errors.first['stage'], 'stage2', reason: '最旧的 2 条被截断');
    expect(errors.last['stage'], 'stage6');
    // 任何条目不得混入用户内容（只有固定中文原因 + slug + 时间戳）。
    for (final e in errors) {
      expect(e['reason'], '本段执行失败');
      expect(e.keys.toSet(), {'stage', 'reason', 'at'});
    }
  });

  testWidgets('③ widget 点按后剪贴板含诊断字段且无照片内容', (tester) async {
    String? clipboardText;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboardText = call.arguments['text'] as String?;
      }
      if (call.method == 'Clipboard.getData') {
        return clipboardText == null ? null : {'text': clipboardText};
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    final db = tempDb();
    SharedPreferences.setMockInitialValues({
      'pipeline_stage_durations': jsonEncode({'enrich': 3.2}),
      'pipeline_stage_checkpoint': jsonEncode({'stage': 'enrich', 'failCount': 1}),
      'pipeline_recent_errors': jsonEncode([
        {'stage': 'ocr', 'reason': '本段执行失败', 'at': 1}
      ]),
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    await tester.pumpWidget(ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        pipelineControllerProvider.overrideWith(() => _PipelineIdle()),
      ],
      child: const MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('复制管线诊断'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    // 云端聚合区退役后列表变短：scrollUntilVisible 的落点可能仍在屏外，
    // 点前再 ensureVisible 把目标瓦片完整带入视口（触摸命中自证）。
    await tester.ensureVisible(find.text('复制管线诊断'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制管线诊断'));
    await tester.pumpAndSettle();

    expect(clipboardText, isNotNull);
    expect(clipboardText, contains('管线诊断'));
    expect(clipboardText, contains('阶段耗时：enrich=3.2s'));
    expect(clipboardText, contains('最近错误：ocr'));
    expect(find.text('诊断信息已复制'), findsOneWidget);
  });
  _l2DiagnosticReasonTests();
}

void _l2DiagnosticReasonTests() {
  test('cluster 回落固定类别进入诊断文本', () {
    final text = formatPipelineDiagnostics(
      durations: const {},
      checkpoint: const {},
      recentErrors: [
        {'stage': 'cluster', 'reason': '云端聚类回落：内存预算不足→本机'}
      ],
      photos: 0,
      clusters: 0,
      events: 0,
      mode: '云端',
    );
    expect(text, contains('最近错误：cluster · 云端聚类回落：内存预算不足→本机'));
  });
}
