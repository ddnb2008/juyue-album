/// T10/E34：管线横幅与失败条。
/// error 态此前无任何 UI（横幅静默消失=用户以为整理完成）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/ui/widgets/pipeline_banner.dart';

void main() {
  testWidgets('PipelineBanner 渲染中文 stage 标签 + 待处理数', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: PipelineBanner(stage: 'enrich', pending: 12),
      ),
    ));
    expect(find.text('智能识别中…'), findsOneWidget);
    expect(find.text('12 张'), findsOneWidget);
  });

  testWidgets('PipelineBanner pending=0 时计数为空串', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: PipelineBanner(stage: 'cluster', pending: 0),
      ),
    ));
    expect(find.text('自动分类中…'), findsOneWidget);
    expect(find.text('0 张'), findsNothing);
    expect(find.text(''), findsOneWidget);
  });

  testWidgets('未知/空 slug 渲染「整理」不漏英文代号', (tester) async {
    for (final stage in ['no_such_stage', '']) {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PipelineErrorBanner(stage: stage, onRetry: () {}),
        ),
      ));
      expect(find.text('整理失败'), findsOneWidget,
          reason: 'slug=$stage 须回退「整理」');
      expect(find.text(stage), findsNothing, reason: '不得裸显英文 slug');
    }
  });

  testWidgets('PipelineErrorBanner 显示失败 + 重试钮，点一次只回调一次',
      (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(stage: 'ocr', onRetry: () => taps++),
      ),
    ));
    expect(find.text('文字识别失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(taps, 0);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(taps, 1, reason: '单次 tap 恰好触发一次 onRetry');
  });

  testWidgets('F2：错误原因中文原文可见（修复指引到得了用户眼前）', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'enrich',
          error: '已暂停：充电并连接 Wi-Fi 后自动继续',
          onRetry: () {},
        ),
      ),
    ));
    expect(find.text('智能识别失败'), findsOneWidget);
    expect(find.text('已暂停：充电并连接 Wi-Fi 后自动继续'), findsOneWidget);
  });

  testWidgets('F2：英文技术异常不外溢到界面', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'enrich',
          error: 'DioException [connection error]: SocketException',
          onRetry: () {},
        ),
      ),
    ));
    expect(find.textContaining('DioException'), findsNothing);
  });

  testWidgets('FI17：运行级异常兜底中文在失败横幅可见', (tester) async {
    final fallback = userFacingError(StateError('SocketException: broken pipe'));
    expect(fallback, '内部错误，请重试');
    expect(userFacingError(StateError('模式已切换')), contains('模式已切换'));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'enrich',
          error: fallback,
          onRetry: () {},
        ),
      ),
    ));
    expect(find.text('智能识别失败'), findsOneWidget);
    expect(find.text('内部错误，请重试'), findsOneWidget);
  });
}
