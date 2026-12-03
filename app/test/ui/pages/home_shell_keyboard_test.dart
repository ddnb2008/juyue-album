// K4（A3）：键盘弹出期间不渲染底栏，收起后恢复。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:juyue_album/ui/pages/home_shell.dart' show HomeShell;

void main() {
  testWidgets('键盘弹出（viewInsets.bottom=300）时无底栏；收起（0）后底栏回来',
      (tester) async {
    // 分支页用空壳：HomeShell 的 build 只读主题和 navigationShell，不碰库。
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (context, state, shell) => HomeShell(navigationShell: shell),
          branches: [
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/',
                  builder: (_, _) => const Scaffold(body: Text('分支页'))),
            ]),
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/classify',
                  builder: (_, _) => const Scaffold(body: Text('分支页'))),
            ]),
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/assistant',
                  builder: (_, _) => const Scaffold(body: Text('分支页'))),
            ]),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp.router(routerConfig: router)));
    await tester.pump();
    final bar = find.byKey(const Key('home_bottom_bar'));
    expect(bar, findsOneWidget);
    expect(find.byKey(const Key('assistant_dock')), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    expect(bar, findsNothing, reason: '键盘弹出期间不渲染底栏');
    expect(find.text('分支页'), findsOneWidget, reason: '页面内容仍在');

    tester.view.resetViewInsets();
    await tester.pump();
    expect(bar, findsOneWidget, reason: '键盘收起后底栏恢复');
    expect(tester.takeException(), isNull);
  });
}
