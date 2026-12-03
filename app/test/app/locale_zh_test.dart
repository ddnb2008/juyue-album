/// E5/S15（2026-11-26）：MaterialApp 锁定中文并接入 Flutter SDK 本地化委托——
/// 系统菜单、返回提示等 Material 内置文案不再夹英文。
library;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/main.dart';

void main() {
  // 与 widget_test 同款种子：已完成引导 → 直接落相册，不走 path_provider 通道。
  setUp(() {
    SharedPreferences.setMockInitialValues({'onboarding_done_v1': 'cloud'});
  });

  testWidgets('MaterialApp 锁定 zh 且带三个本地化委托，内置文案为中文',
      (tester) async {
    await tester.pumpWidget(const ProviderScope(child: AlbumAgentApp()));
    await tester.pumpAndSettle();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.locale, const Locale('zh'));
    expect(app.supportedLocales, const [Locale('zh')]);
    expect(
      app.localizationsDelegates,
      unorderedEquals([
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ]),
    );
    // 委托真正生效：Material 内置「返回」提示为中文。
    final ctx = tester.element(find.byType(Navigator).first);
    expect(MaterialLocalizations.of(ctx).backButtonTooltip, '返回');
  });
}
