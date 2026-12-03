import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/motion.dart';

void main() {
  testWidgets('首帧不动画：opacity 直接为 1', (tester) async {
    await tester.pumpWidget(const _Harness(index: 0));
    expect(_opacityOf(tester), 1.0);
  });

  testWidgets('index 变化：先降到 0 再淡回 1；同 index 重建不重触发', (tester) async {
    await tester.pumpWidget(const _Harness(index: 0));
    await tester.pumpWidget(const _Harness(index: 1));
    await tester.pump(const Duration(milliseconds: 75));
    final mid = _opacityOf(tester);
    expect(mid, lessThan(1.0));
    expect(mid, greaterThan(0.0));
    await tester.pumpAndSettle();
    expect(_opacityOf(tester), 1.0);
    // 同 index 重建：半程也不应重新从 0 淡入
    await tester.pumpWidget(_Harness(index: 1, key: const ValueKey('b')));
    await tester.pump(const Duration(milliseconds: 75));
    expect(_opacityOf(tester), 1.0);
  });
}

double _opacityOf(WidgetTester tester) {
  // Find the FadeTransition that wraps the Text child (direct child of TabFade)
  return tester.widget<FadeTransition>(
    find.ancestor(
      of: find.text('x'),
      matching: find.byType(FadeTransition),
    ).first,
  ).opacity.value;
}

class _Harness extends StatelessWidget {
  const _Harness({super.key, required this.index});
  final int index;
  @override
  Widget build(BuildContext context) =>
      MaterialApp(home: Scaffold(body: TabFade(index: index, child: const Text('x'))));
}