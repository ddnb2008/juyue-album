// Task 6: 设置页瀑布流列数选项测试。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';

void main() {
  testWidgets('设置页有「瀑布流列数」选项，2/3/4 三选一', (tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();

    // Scroll down until we find the "相册显示" section
    await tester.scrollUntilVisible(
      find.text('相册显示'),
      300,
      scrollable: find.byType(Scrollable).first,
    );

    // Find "瀑布流列数" option
    expect(find.text('瀑布流列数'), findsOneWidget);

    // Find SegmentedButton with 2/3/4 options
    expect(find.widgetWithText(SegmentedButton<int>, '2列'), findsOneWidget);
    expect(find.widgetWithText(SegmentedButton<int>, '3列'), findsOneWidget);
    expect(find.widgetWithText(SegmentedButton<int>, '4列'), findsOneWidget);
  });

  testWidgets('瀑布流列数标题与说明各占一行，选择器独占整行', (tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(home: SettingsPage()),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('瀑布流列数'),
      300,
      scrollable: find.byType(Scrollable).first,
    );

    final titleRect = tester.getRect(find.text('瀑布流列数'));
    final descRect = tester.getRect(find.text('2 列'));
    final selectorRect = tester.getRect(find.byType(SegmentedButton<int>));
    expect(descRect.top, greaterThanOrEqualTo(titleRect.bottom),
        reason: '说明行不与标题重叠');
    expect(selectorRect.top, greaterThanOrEqualTo(descRect.bottom),
        reason: '选择器在独立一行');
    expect(selectorRect.width, greaterThan(300),
        reason: '选择器占满整行，不挤在 ListTile.trailing');
    // J-1（2026-11-25 设备观察轮）：说明行须与标题左对齐——
    // 说明若落在行首（图标下方），此处失败。
    expect(
      tester.getTopLeft(find.text('2 列')).dx,
      closeTo(tester.getTopLeft(find.text('瀑布流列数')).dx, 1),
      reason: '说明行与标题左对齐，不挂在图标下方',
    );
  });
}