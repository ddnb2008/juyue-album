import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dart:io';

import 'package:juyue_album/app/theme.dart';
import 'package:juyue_album/ui/tokens.dart';
import 'package:juyue_album/ui/widgets/media_card.dart';
import 'package:juyue_album/ui/widgets/section_header.dart';

/// U2-theme-surgery（2026-11-14 去 AI 味排版批）：主题字体手术验证。
///
/// 三块判别：
/// 1. labelMedium/labelSmall 槽位补齐且解析为 DMSans（此前缺位→Chip/Tab
///    回落 Roboto，中西混排「AI 味」根因）；
/// 2. AppType 数字展示槽位解析为 Fraunces 衬线（U1 注册的字体族）；
/// 3. CJK 字距守卫：中文为主的应用里，主题已定义槽位一律 letterSpacing ≥ 0，
///    负字距会挤压系统 fallback 的中文字形。
void main() {
  final theme = buildAppTheme();

  test('labelMedium/labelSmall 槽位存在且解析为 DMSans', () {
    expect(theme.textTheme.labelMedium, isNotNull);
    expect(theme.textTheme.labelSmall, isNotNull);
    expect(theme.textTheme.labelMedium!.fontFamily, 'DMSans');
    expect(theme.textTheme.labelSmall!.fontFamily, 'DMSans');
    // 尺寸沿 M3 档：labelMedium=12 / labelSmall=11。
    expect(theme.textTheme.labelMedium!.fontSize, 12);
    expect(theme.textTheme.labelSmall!.fontSize, 11);
  });

  test('AppType 数字槽位解析为 Fraunces（monthNum/dateNum/countNum）', () {
    expect(AppType.monthNum.fontFamily, 'Fraunces');
    expect(AppType.monthNum.fontSize, 22);
    expect(AppType.monthNum.fontWeight, FontWeight.w600);

    expect(AppType.dateNum.fontFamily, 'Fraunces');
    expect(AppType.dateNum.fontSize, 15);
    expect(AppType.dateNum.fontWeight, FontWeight.w400);

    expect(AppType.countNum.fontFamily, 'Fraunces');
    expect(AppType.countNum.fontSize, 12);
    expect(AppType.countNum.fontWeight, FontWeight.w600);
  });

  test('CJK 字距守卫：主题自有槽位全部存在且 letterSpacing ≥ 0', () {
    // 守卫面=本主题显式定义的 13 个 TextTheme 槽位 + 4 个组件标签样式。
    // displaySmall/headlineSmall 未定义（回落 Typography Roboto 默认）
    // 不在守卫面——label 两槽与 headlineMedium（TYPO-onboard）已补齐。
    final slots = <String, TextStyle?>{
      'displayLarge': theme.textTheme.displayLarge,
      'displayMedium': theme.textTheme.displayMedium,
      'headlineLarge': theme.textTheme.headlineLarge,
      'headlineMedium': theme.textTheme.headlineMedium,
      'titleLarge': theme.textTheme.titleLarge,
      'titleMedium': theme.textTheme.titleMedium,
      'titleSmall': theme.textTheme.titleSmall,
      'bodyLarge': theme.textTheme.bodyLarge,
      'bodyMedium': theme.textTheme.bodyMedium,
      'bodySmall': theme.textTheme.bodySmall,
      'labelLarge': theme.textTheme.labelLarge,
      'labelMedium': theme.textTheme.labelMedium,
      'labelSmall': theme.textTheme.labelSmall,
      'appBarTitle': theme.appBarTheme.titleTextStyle,
      'chipLabel': theme.chipTheme.labelStyle,
      'filledButtonTextStyle': theme.filledButtonTheme.style?.textStyle
          ?.resolve(const <WidgetState>{}),
    };
    // UI 文案全中文：任何自有槽位都可能承载中文，负字距挤压
    // 系统 fallback 中文字形（AI 味来源之一）→ 一律 ≥ 0 或不设。
    slots.forEach((name, style) {
      expect(style, isNotNull, reason: '$name 槽位缺失（回落 Roboto）');
      final ls = style!.letterSpacing;
      expect(ls == null || ls >= 0, isTrue,
          reason: '$name letterSpacing=$ls 为负（CJK 挤压）');
    });
  });

  test('headlineMedium 槽位解析为 SpaceGrotesk 标题链（TYPO-onboard）', () {
    // 此前缺位→onboarding 页标题回落 Roboto；补齐后同 App 标题字族。
    final style = theme.textTheme.headlineMedium;
    expect(style, isNotNull, reason: 'headlineMedium 槽位缺失（回落 Roboto）');
    expect(style!.fontFamily, 'SpaceGrotesk');
    expect(style.fontSize, 24);
    expect(style.fontWeight, FontWeight.w600);
    final ls = style.letterSpacing;
    expect(ls == null || ls >= 0, isTrue,
        reason: 'headlineMedium letterSpacing=$ls 为负（CJK 挤压）');
  });

  test('navigationBarTheme 死配置已移除（自绘底栏后零消费者，C1）', () {
    // wave1 T3 换自绘底栏后 NavigationBar 全库零实例，主题块属死配置；
    // 移除后零渲染回归（底栏渲染走 home_shell 自绘，不经此槽）。
    // ThemeData.navigationBarTheme 是合并 getter（未设也返默认非 null），
    // 判别面只能锁源码：主题源不得再出现该配置族。
    final src = File('lib/app/theme.dart').readAsStringSync();
    expect(src.contains('navigationBarTheme'), isFalse,
        reason: 'theme.dart 仍含 navigationBarTheme 死配置');
    expect(src.contains('NavigationBarThemeData'), isFalse,
        reason: 'theme.dart 仍含 NavigationBarThemeData');
    expect(src.contains('NavigationDestinationLabelBehavior'), isFalse,
        reason: 'theme.dart 仍含 NavigationDestinationLabelBehavior');
  });

  testWidgets('SectionHeader 标题不再带负字距覆盖（随 titleMedium ≥0）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(),
      home: const Scaffold(body: SectionHeader('测试节头', count: 3)),
    ));
    final text = tester.widget<Text>(find.text('测试节头'));
    expect(text.style, isNotNull);
    // titleMedium 家族 = SpaceGrotesk（证明槽位解析而非裸样式）。
    expect(text.style!.fontFamily, 'SpaceGrotesk');
    final ls = text.style!.letterSpacing;
    expect(ls == null || ls >= 0, isTrue, reason: 'letterSpacing=$ls 为负');
  });

  testWidgets('ListMediaCard 标题不再带负字距覆盖（U5 收口，随 titleSmall ≥0）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(),
      home: const Scaffold(
          body: ListMediaCard(title: '测试事件卡', pill: '3 张')),
    ));
    final text = tester.widget<Text>(find.text('测试事件卡'));
    expect(text.style, isNotNull);
    final ls = text.style!.letterSpacing;
    expect(ls == null || ls >= 0, isTrue, reason: 'letterSpacing=$ls 为负');
  });

  test('CJK 字距源码契约：classify_page/media_card 不得再写负 letterSpacing（U5）',
      () {
    // classify_page 的覆盖点在 ConsumerStatefulWidget 内（泵整页需
    // provider/DB，重）——按仓库 grep 契约先例锁源码：两文件精确路径，
    // 负字距模式再现即失败。media_card 已有上方 widget 级实证，此处
    // 双保险防回归。
    const guarded = <String>[
      'lib/ui/pages/classify_page.dart',
      'lib/ui/widgets/media_card.dart',
    ];
    final pattern = RegExp(r'letterSpacing\s*:\s*-');
    for (final path in guarded) {
      final source = File(path).readAsStringSync();
      expect(pattern.allMatches(source), isEmpty,
          reason: '$path 仍含负 letterSpacing 覆盖（CJK 挤压回归）');
    }
  });
}
