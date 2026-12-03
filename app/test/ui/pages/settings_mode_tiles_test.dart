// #79/#275/#276：设置页模式瓦片——加载态不谎报档位；离线→在线 OCR
// 的出端开关给一次征询；取消不落档。
//
// 注：mock prefs 的读档 microtask 在首个 pump 内即完成，「模式加载中…」
// 分支无法在 widget 测试里定格观察（真实设备慢读档时生效）；可观察契约
// 是读档后副标题与真实档位一致 + 出端开关征询。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/ocr/ocr_mode.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/settings/model_mode_switch.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';

Future<void> _pump(WidgetTester tester, {Map<String, Object>? seed}) async {
  SharedPreferences.setMockInitialValues(seed ?? {});
  await tester.pumpWidget(const ProviderScope(
    child: MaterialApp(home: SettingsPage()),
  ));
  await tester.pumpAndSettle();
}

Future<void> _scrollToOcrTile(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    find.text('在线 OCR（PP-OCRv6 云）'),
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  // #275/#276：读档后副标题必须与真实档位一致（不再让加载默认值谎报）。
  testWidgets('更新后陈旧 enrich_mode=legacy 不出现云端聚合开关，模式入口仍在',
      (tester) async {
    await _pump(tester, seed: {'enrich_mode': 'legacy', 'ocr_mode': 'offline'});

    expect(find.textContaining('云端聚合'), findsNothing,
        reason: '开关退役：陈旧偏好值不得渲染任何云端聚合节点');
    expect(find.textContaining('旧模式：'), findsNothing);
    expect(find.textContaining('当前模式：'), findsOneWidget,
        reason: '处理方式入口照常渲染（档位卡仍显示当前档位）');

    await tester.scrollUntilVisible(
      find.text('本地 paddle · 隐私 · 无需联网'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('本地 paddle · 隐私 · 无需联网'), findsOneWidget,
        reason: 'OCR 离线档副标题如实呈现');
  });

  testWidgets('M3：偏好损坏时设置页照常渲染，档位行只在模式卡一处，不触发出站', (tester) async {
    // 整页注入平台级读档失败会让其他 tile 的异步读取一并冒到 FlutterError；
    // 读失败本身的 fail-closed 契约由 active_mode_test 的单元夹具锁定，
    // 此处用类型损坏值验证页面可渲染。
    // S1（2026-11-26）：原断言「当前模式：云端模式」命中的是「本地模型管理」
    // 副标题里的展示回退（displayCurrent），该行已删；模式卡走严格读档路径
    // （损坏值按本地档 fail-closed，不谎报云端）。这里只锁页面可渲染且档位行唯一。
    SharedPreferences.setMockInitialValues({'active_mode': 1});
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前模式：'), findsOneWidget,
        reason: '当前档位只在上方模式卡一处显示，无出站');
  });

  // #79：离线→在线 OCR 是照片 OCR 内容出端的开关，开启前征询；
  // 取消则不落档、瓦片保持离线。
  testWidgets('#79: 开在线 OCR 先征询，取消不换档', (tester) async {
    await _pump(tester);
    await _scrollToOcrTile(tester);

    await tester.tap(find.text('在线 OCR（PP-OCRv6 云）'));
    await tester.pumpAndSettle();
    expect(find.text('开启在线 OCR？'), findsOneWidget,
        reason: '离线→在线必须先征询（照片内容出端）');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('开启在线 OCR？'), findsNothing);
    expect(find.textContaining('本地 paddle'), findsOneWidget,
        reason: '取消后保持离线档');
    expect(find.textContaining('质量略高'), findsNothing);
    expect(await OcrModeStore.load(), OcrMode.offline, reason: '取消不落档');
  });

  testWidgets('#79: 确认后落在线档，副标题随之切换', (tester) async {
    await _pump(tester, seed: {'ocr_mode': 'offline'});
    await _scrollToOcrTile(tester);

    await tester.tap(find.text('在线 OCR（PP-OCRv6 云）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开启'));
    await tester.pumpAndSettle();

    expect(find.textContaining('质量略高'), findsOneWidget);
    expect(find.textContaining('本地 paddle'), findsNothing);
    expect(await OcrModeStore.load(), OcrMode.online);
  });

  // S1（2026-11-26）：「本地模型管理」副标题按真实出网口径描述两档。
  String modelTileSubtitle(WidgetTester tester) {
    final tile = find.widgetWithText(ListTile, '本地模型管理');
    final subtitles = tester
        .widgetList<Text>(find.descendant(of: tile, matching: find.byType(Text)))
        .map((t) => t.data ?? '')
        .where((s) => s.startsWith('云端处理：'));
    return subtitles.single;
  }

  testWidgets('S1: 云端句带真实上传长边，不再写 512 缩略图，也不重复当前档位',
      (tester) async {
    await _pump(tester);

    final subtitle = modelTileSubtitle(tester);
    expect(subtitle, contains('长边 ${AppConfig.enrichUploadLongEdge}'),
        reason: '上传长边取自 AppConfig.enrichUploadLongEdge');
    expect(subtitle, contains('助手在云端档还会发送你的提问与历史、检索词'));
    expect(subtitle, contains('OCR 文字/文件名/日期/GPS/人物与分类名称'));
    expect(subtitle, contains('以及你看过的照片缩略图'));
    expect(subtitle, isNot(contains('512 缩略图上传 MaaS')));
    expect(subtitle, isNot(contains('当前模式：')));
    // 当前档位只剩上方模式卡一处（与上文 :68 断言同款）。
    expect(find.textContaining('当前模式：'), findsOneWidget);
  });

  testWidgets('S1: 本地句与「切换到本地模式」确认对话框原文逐字一致', (tester) async {
    await _pump(tester);
    final subtitle = modelTileSubtitle(tester);
    final localLine =
        subtitle.split('\n').singleWhere((l) => l.startsWith('本地处理：'));
    // m10（安全批次 2 S13）：本地句后多了一句对话记录留存口径——比对只取
    // 切档语义的首句。
    final localSentence = localLine
        .substring('本地处理：'.length)
        .split('对话记录保存在本机应用目录')[0];

    // 读对话框原文：独立注入控制器（云端档 + 组 A 齐备 → 按钮可点），不落盘。
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ModeSwitchTile(
          controller: ModeSwitchController(
            current: () async => ActiveMode.cloud,
            missingNames: () async => const [],
            setActiveMode: (_) async {},
          ),
          missingNamesOverride: const [],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    expect(find.text('切换到本地模式？'), findsOneWidget);
    final dialogText =
        tester.widget<Text>(find.textContaining('仅在本地处理')).data!;
    expect(localSentence, dialogText,
        reason: '副标题本地句不得出现对话框没有的说法');
  });

  testWidgets('m10：出网说明含对话记录留存一句', (tester) async {
    await _pump(tester);
    expect(find.textContaining('对话记录保存在本机应用目录，清空对话或删除会话后不再保留。'),
        findsOneWidget);
  });
}
