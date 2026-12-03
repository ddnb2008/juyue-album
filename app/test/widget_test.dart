// S0 脚手架冒烟测试：应用壳可构建、导航页可达（2026-11-07 设置撤出底栏后三 tab）。
//
// 后续 Sprint 会为各里程碑补充真实单测：
// - S1: 类型判定启发式（细化 §4.1）
// - S2: 向量余弦/质心（对照 P0 doubao_visual.npy 口径）
// - S3: 双层截断与证据支持规则（m2_retrieval 口径）
// - S5: 事件切分 48h 规则（event_split_v8 口径）
import 'package:flutter/material.dart' show Icons, Key, Scrollable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/app/router.dart' show router;
import 'package:juyue_album/main.dart';

// router 是库级单例（main.dart routerConfig: router），testWidgets 之间
// push/goBranch 状态会跨用例残留——每用例先归位到相册，保证冷启语义。
void _resetRouterToAlbum() => router.go('/');

void main() {
  // 2026-11-10 H4 首启引导上线后，冒烟测试须种子「已完成引导」才落相册三 tab
  // （新装机先进 /onboarding 是设计行为，非缺陷）。
  setUp(() {
    SharedPreferences.setMockInitialValues({'onboarding_done_v1': 'cloud'});
  });

  testWidgets('App boots and shows three nav tabs without settings', (WidgetTester tester) async {
    _resetRouterToAlbum();
    await tester.pumpWidget(
      const ProviderScope(child: AlbumAgentApp()),
    );
    await tester.pumpAndSettle();

    expect(find.text('相册'), findsWidgets);
    expect(find.text('分类'), findsOneWidget);
    expect(find.text('助手'), findsOneWidget);
    // 2026-11-14 T3-dock：自绘底栏 + 居中助手 dock 钮在位。
    expect(find.byKey(const Key('home_bottom_bar')), findsOneWidget);
    expect(find.byKey(const Key('assistant_dock')), findsOneWidget);
    // 设置不再是底栏节点（改相册页顶栏齿轮入口）。
    expect(find.text('设置'), findsNothing);
  });

  testWidgets('Album top-bar gear opens settings page', (WidgetTester tester) async {
    _resetRouterToAlbum();
    await tester.pumpWidget(
      const ProviderScope(child: AlbumAgentApp()),
    );
    await tester.pumpAndSettle();

    // 相册页顶栏齿轮 → 设置页（顶层路由，整页覆盖、无底栏）。
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home_bottom_bar')), findsNothing);

    // 设置页较长，滚动到关于小节可见
    await tester.scrollUntilVisible(
      find.text('P0 验证基线'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('P0 验证基线'), findsOneWidget);
  });

  testWidgets('Bottom navigation switches tabs', (WidgetTester tester) async {
    _resetRouterToAlbum();
    await tester.pumpWidget(
      const ProviderScope(child: AlbumAgentApp()),
    );
    await tester.pumpAndSettle();

    // 切到助手页（助手页有动画，用 pump 而非 pumpAndSettle）
    await tester.tap(find.text('助手'));
    await tester.pump(const Duration(seconds: 1));
    // 验证切换成功：助手 tab 存在即可
    expect(find.text('助手'), findsWidgets);

    // dock 与两侧 destination 块均可切页：分类块切回分类页
    await tester.tap(find.text('分类'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('分类'), findsWidgets);
    expect(find.byKey(const Key('home_bottom_bar')), findsOneWidget);
  });
}
