import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/app/theme.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/pages/map_page.dart';
import 'package:juyue_album/ui/tokens.dart';
import 'package:juyue_album/ui/widgets/pipeline_banner.dart';

import '../helpers/ui_kit.dart' show kTinyPng;

/// U4-textstyle-consolidation（2026-11-14 去 AI 味排版批）：裸 TextStyle 收敛
/// 进主题槽位后的解析锁。
///
/// 判别面（每个迁移文件至少一条锁）：
/// 1. PipelineBanner/PipelineErrorBanner 主标签：labelMedium 槽基档 +
///    fontSize 钉回 13（无 13px 槽位），family 显式 DMSans、w500、
///    onPrimary/onError 色随 copyWith 保留；
/// 2. 管线待处理计数「N 张」：bodySmall 基档 + 数字 run 换 countNum
///    （Fraunces 12/w600，CountPill 同款 idiom）；
/// 3. 助手页问候语：titleMedium 槽（SpaceGrotesk 16/w600）；
/// 4. 清理提案卡标题：titleSmall 槽（DMSans 14/w600）。
/// 照片详情页四处均为 kept（纯色覆盖/任意色 chip 无槽位等价），无迁移无锁。
void main() {
  final theme = buildAppTheme();

  testWidgets('PipelineBanner 主标签走 labelMedium 槽+计数 run 换 countNum',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: const Scaffold(
          body: PipelineBanner(stage: 'nonexistent-slug', pending: 3)),
    ));
    await tester.pump();
    await tester.pump();

    // 主标签：槽位解析而非裸样式（DMSans 显式 + w500 + 尺寸钉 13）。
    final label = tester.widget<Text>(find.text('整理中…'));
    expect(label.style!.fontFamily, 'DMSans');
    expect(label.style!.fontWeight, FontWeight.w500);
    expect(label.style!.fontSize, 13);
    final ctx = tester.element(find.text('整理中…'));
    expect(label.style!.color,
        Theme.of(ctx).colorScheme.onPrimary);

    // 计数「3 张」：基档 12px + 数字 run 换 countNum 衬线。
    final count = tester.widget<Text>(find.text('3 张'));
    final root = count.textSpan! as TextSpan;
    expect(root.style!.fontSize, 12);
    expect(root.style!.fontFamily, 'DMSans');
    expect(root.children, hasLength(2));
    final digits = root.children![0] as TextSpan;
    expect(digits.text, '3');
    expect(digits.style!.fontFamily, AppType.countNum.fontFamily); // Fraunces
    expect(digits.style!.fontSize, 12);
    expect(digits.style!.fontWeight, FontWeight.w600);
  });

  testWidgets('PipelineErrorBanner 主标签走 labelMedium 槽（onError 保留）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: Scaffold(
        body: PipelineErrorBanner(
          stage: 'nonexistent-slug',
          onRetry: () {},
          error: '已暂停：充电并连接 Wi-Fi 后自动继续',
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();

    final label = tester.widget<Text>(find.text('整理失败'));
    expect(label.style!.fontFamily, 'DMSans');
    expect(label.style!.fontWeight, FontWeight.w500);
    expect(label.style!.fontSize, 13);
    final ctx = tester.element(find.text('整理失败'));
    expect(label.style!.color, Theme.of(ctx).colorScheme.onError);
  });

  testWidgets('助手页问候语走 titleMedium 槽（SpaceGrotesk 16/w600）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('u4_assist_greet');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    await tester.pumpWidget(UncontrolledProviderScope(
      container: ProviderContainer(
        overrides: assistantDbOverridesForTest(db),
      ),
      child: MaterialApp(theme: theme, home: Scaffold(body: AssistantPage())),
    ));
    // Shimmer repeat 动画永不停歇，禁 pumpAndSettle（既有锚）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));

    final greeting = tester.widget<Text>(find.textContaining('先到相册页点「扫描照片」'));
    expect(greeting.style!.fontFamily, 'SpaceGrotesk');
    expect(greeting.style!.fontSize, 16);
    expect(greeting.style!.fontWeight, FontWeight.w600);
  });

  testWidgets('清理提案卡标题走 titleSmall 槽（DMSans 14/w600）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('u4_assist_card');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 8; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(
      overrides: assistantDbOverridesForTest(db),
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: theme, home: Scaffold(body: AssistantPage())),
    ));
    container
        .read(assistantControllerProvider.notifier)
        .debugAddConfirmCard(
            CleanupProposal([for (var i = 0; i < 8; i++) 'p$i'], '近重复'));
    await tester.pump();
    await tester.pump();
    await tester.pump(); // FutureBuilder 多帧

    // B1（165b7d4）起标题=Text.rich：基础样式仍 titleSmall，数字段走 countNum 数字槽。
    final title = tester.widgetList<Text>(find.byType(Text)).firstWhere(
        (t) => t.textSpan?.toPlainText() == '找到 8 张照片，建议删除');
    expect(title.textSpan!.style!.fontFamily, 'DMSans');
    expect(title.textSpan!.style!.fontWeight, FontWeight.w600);
    expect(title.textSpan!.style!.fontSize, 14);
  });

  // ── C1-registered-fixes（2026-11-14）：U4 遗留三处收尾 ──

  testWidgets('MapPage 空态文案走 bodyLarge/bodyMedium 槽（色保留）（C1）',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('u4_map_slot');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    await tester.pumpWidget(UncontrolledProviderScope(
      container: ProviderContainer(
        overrides: [appDatabaseProvider.overrideWith((ref) => db)],
      ),
      child: MaterialApp(theme: theme, home: const Scaffold(body: MapPage())),
    ));
    await tester.pump();
    await tester.pump();

    // 槽位判别面：fontFamily=DMSans（裸 TextStyle 无字体字段=回落 Roboto）。
    final title = tester.widget<Text>(find.text('暂无带位置信息的照片'));
    expect(title.style!.fontFamily, 'DMSans'); // bodyLarge 槽
    expect(title.style!.fontSize, 16);
    expect(title.style!.color, Colors.grey);

    final sub = tester.widget<Text>(
        find.text('照片的位置信息来自拍摄时的 GPS 信号，部分相机或截图不含位置'));
    expect(sub.style!.fontFamily, 'DMSans'); // bodyMedium 槽
    expect(sub.style!.fontSize, 14);
    expect(sub.style!.color, Colors.grey);
  });

  test('MapPage 源码契约：不再有裸 TextStyle（C1 收敛收尾，含瓦片失败覆盖层）',
      () {
    // 覆盖层样式在 State.build 内（泵瓦片全败链路重）——按本文件 grep
    // 契约先例锁源码；三处迁移全部完成后裸 TextStyle 应为零命中。
    final src = File('lib/ui/pages/map_page.dart').readAsStringSync();
    expect(src.contains('TextStyle('), isFalse,
        reason: 'map_page 裸 TextStyle 应收敛进主题槽位');
  });
}
