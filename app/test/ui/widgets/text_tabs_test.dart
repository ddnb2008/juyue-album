import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

void main() {
  group('TextTabs', () {
    testWidgets('indicator-only: 选中tab有指示条，未选中tab无指示条', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TextTabs<String>(
              tabs: const [
                (value: 'a', label: '选项A'),
                (value: 'b', label: '选项B'),
                (value: 'c', label: '选项C'),
              ],
              selected: 'a',
              onSelected: (_) {},
            ),
          ),
        ),
      );

      // 选中 tab (a) 应该有 Container 作为指示条
      final selectedTab = find.widgetWithText(GestureDetector, '选项A');
      expect(selectedTab, findsOneWidget);

      // 直接找 Container 作为指示条（在 Column 内）
      // 选中 tab 的结构：GestureDetector > Padding > Column > [IntrinsicWidth > Column > [Text, Container]], ...
      // 所以要找 GestureDetector 内的 Container
      final containers = find.descendant(
        of: selectedTab,
        matching: find.byType(Container),
      );
      expect(containers, findsWidgets, reason: '选中tab应该有Container');

      // 找到带有 decoration 的 Container（即指示条）
      final indicator = find.descendant(
        of: selectedTab,
        matching: find.byWidgetPredicate((widget) =>
            widget is Container &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).color != null),
      );
      expect(indicator, findsWidgets, reason: '选中tab应该有带颜色的指示条');

      // 未选中的 tab (b) 不应该有指示条
      final unselectedTabB = find.widgetWithText(GestureDetector, '选项B');
      expect(unselectedTabB, findsOneWidget);

      // 在未选中 tab 中找带 decoration 的 Container
      final indicatorB = find.descendant(
        of: unselectedTabB,
        matching: find.byWidgetPredicate((widget) =>
            widget is Container &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).color != null),
      );
      expect(indicatorB, findsNothing, reason: '未选中tab不应该有带颜色的指示条');
    });

    testWidgets('tap-switch: 点未选中tab触发回调，点已选中tab无回调', (tester) async {
      String? selectedValue;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TextTabs<String>(
              tabs: const [
                (value: 'a', label: '选项A'),
                (value: 'b', label: '选项B'),
              ],
              selected: 'a',
              onSelected: (value) {
                selectedValue = value;
              },
            ),
          ),
        ),
      );

      // 点未选中的 tab (b)
      await tester.tap(find.text('选项B'));
      await tester.pumpAndSettle();

      // 回调应该被触发，值为 'b'
      expect(selectedValue, 'b', reason: '点未选中tab应该触发onSelected回调');

      // 重置
      selectedValue = null;

      // 点已选中的 tab (a)
      await tester.tap(find.text('选项A'));
      await tester.pumpAndSettle();

      // 回调不应该被触发
      expect(selectedValue, isNull, reason: '点已选中tab不应该触发onSelected回调');
    });
  });
}