import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/ui/tokens.dart';
import 'package:juyue_album/ui/widgets/section_check_state.dart';
import 'package:juyue_album/ui/widgets/section_header.dart';

/// U3-numerals-restyle（2026-11-14 去 AI 味排版批）：三处数字展示位换装判别。
///
/// 1. 月头：'2026年12月' → '2026 · 12' 整段 monthNum（Fraunces 22/w600、
///    onSurface 色），月份去前导零；「未知时间」等非月份标签走原样式；
///    maxExtent/minExtent 32→44。
/// 2. CountPill：数字 run 换 countNum（Fraunces 12/w600）、「张」随
///    bodySmall 父级（字色继承，不写死）。
/// 3. 日头：SectionHeader(serifDate) 日期数字 run 换 dateNum（Fraunces
///    15/w400）、「月/日/周X」随标题槽走；默认关，非日期节头照旧。
/// 4. 长标签（12月/2026）三处 pump 零溢出（maxExtent 升档验证）。
void main() {
  testWidgets('月头渲染 2026 · 12 衬线数字段且 maxExtent/minExtent=44',
      (tester) async {
    final delegate = MonthHeaderDelegate(ym: '2026年12月', count: 999);
    expect(delegate.maxExtent, 44);
    expect(delegate.minExtent, 44);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(ym: '2026年12月', count: 999),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);

    final title = tester.widget<Text>(find.text('2026 · 12'));
    expect(title.style!.fontFamily, AppType.monthNum.fontFamily); // Fraunces
    expect(title.style!.fontSize, 22);
    expect(title.style!.fontWeight, FontWeight.w600);
    final ctx = tester.element(find.text('2026 · 12'));
    expect(title.style!.color, Theme.of(ctx).colorScheme.onSurface);

    // 计数段：数字 run 换 countNum，「张」随父级 bodySmall。
    final count = tester.widget<Text>(find.text('999 张'));
    final countRoot = count.textSpan! as TextSpan;
    expect(countRoot.children, hasLength(2));
    final digits = countRoot.children![0] as TextSpan;
    expect(digits.text, '999');
    expect(digits.style!.fontFamily, AppType.countNum.fontFamily);
    expect(digits.style!.fontSize, 12);
    expect(digits.style!.fontWeight, FontWeight.w600);
    // 字色不设 → 随父级继承（写死颜色=深浅模式漂移）。
    expect(digits.style!.color, isNull);
    final zhang = countRoot.children![1] as TextSpan;
    expect(zhang.text, ' 张');
    expect(zhang.style, isNull);
  });

  testWidgets('月头月份去前导零：2026年08月 → 2026 · 8', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(ym: '2026年08月'),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('2026 · 8'), findsOneWidget);
    expect(find.text('2026年08月'), findsNothing);
  });

  testWidgets('月头非月份标签（未知时间）走原 bodySmall', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(ym: '未知时间'),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    final label = tester.widget<Text>(find.text('未知时间'));
    expect(label.style!.fontFamily, isNot(AppType.monthNum.fontFamily));
  });

  testWidgets('CountPill：数字段 countNum、「张」随系统字体（两段）',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: CountPill('12 张')),
    ));
    expect(tester.takeException(), isNull);
    final text = tester.widget<Text>(find.text('12 张'));
    final root = text.textSpan! as TextSpan;
    final children = root.children!;
    expect(children, hasLength(2));
    final digits = children[0] as TextSpan;
    expect(digits.text, '12');
    expect(digits.style!.fontFamily, AppType.countNum.fontFamily); // Fraunces
    expect(digits.style!.fontSize, AppType.countNum.fontSize);
    expect(digits.style!.fontWeight, FontWeight.w600);
    expect(digits.style!.color, isNull); // 字色随父级 primary 继承
    final cjk = children[1] as TextSpan;
    expect(cjk.text, ' 张');
    expect(cjk.style, isNull);
    // 父级档仍为 bodySmall（12px）+ primary 色。
    final ctx = tester.element(find.text('12 张'));
    expect(root.style!.fontSize, 12);
    expect(root.style!.color, Theme.of(ctx).colorScheme.primary);
  });

  testWidgets('日头：日期数字段 dateNum、「周X」随标题槽', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SectionHeader('11月14日 周五', serifDate: true)),
    ));
    expect(tester.takeException(), isNull);
    final text = tester.widget<Text>(find.text('11月14日 周五'));
    final root = text.textSpan! as TextSpan;
    final children = root.children!;
    expect(children, hasLength(4)); // 11 / 月 / 14 / 日 周五
    final d1 = children[0] as TextSpan;
    expect(d1.text, '11');
    expect(d1.style!.fontFamily, AppType.dateNum.fontFamily); // Fraunces
    expect(d1.style!.fontSize, AppType.dateNum.fontSize);
    expect(d1.style!.fontWeight, FontWeight.w400);
    expect((children[1] as TextSpan).text, '月');
    expect((children[1] as TextSpan).style, isNull);
    final d2 = children[2] as TextSpan;
    expect(d2.text, '14');
    expect(d2.style!.fontFamily, AppType.dateNum.fontFamily);
    final tail = children[3] as TextSpan;
    expect(tail.text, '日 周五'); // 周X 随标题槽，不衬线化
    expect(tail.style, isNull);
  });

  testWidgets('SectionHeader 默认不衬线化（非日期节头照旧）', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SectionHeader('测试节头', count: 3)),
    ));
    expect(tester.takeException(), isNull);
    final text = tester.widget<Text>(find.text('测试节头'));
    expect(text.textSpan, isNull); // 纯 Text，无混排拆分
    // 计数 pill 仍统一受益（countNum 数字段）。
    final pill = tester.widget<Text>(find.text('3 张'));
    final pillRoot = pill.textSpan! as TextSpan;
    expect((pillRoot.children![0] as TextSpan).style!.fontFamily,
        AppType.countNum.fontFamily);
  });

  testWidgets('长标签零溢出：月头（2026年12月 + 999 张）', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(ym: '2026年12月', count: 999),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
  });

  testWidgets('长标签零溢出：日头（12月31日 周三 + 1024 张）', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            SectionHeader('12月31日 周三', count: 1024, serifDate: true),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
  });

  testWidgets('长标签零溢出：CountPill（1024 张）', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: CountPill('1024 张')),
    ));
    expect(tester.takeException(), isNull);
  });

  // B1 批：月头勾选钮触点 + 计数文本对比度（既有 44 头高不变）。
  testWidgets('月头勾选钮默认约束触点≈44×44（不再 padding:zero 压扁）且零溢出',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(
                ym: '2026年12月',
                count: 9,
                selectionMode: true,
                checkState: SectionCheckState.none,
                onCheckTap: () {},
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);

    final btn = tester.widget<IconButton>(find.byType(IconButton));
    // constraints/padding 覆盖已删：默认 IconButton 约束生效（48 最小，
    // 被头高 44 钳到 44，不再缩到 ~20×20）。
    expect(btn.constraints, isNull);
    expect(btn.padding, isNull);
    final size = tester.getSize(find.byType(IconButton));
    expect(size.height, greaterThanOrEqualTo(40));
    expect(size.width, greaterThanOrEqualTo(40));
  });

  testWidgets('月头勾选钮点按可进整月勾选回调（触点可达=行为可达）',
      (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(
                ym: '2026年12月',
                count: 9,
                selectionMode: true,
                checkState: SectionCheckState.none,
                onCheckTap: () => taps++,
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    await tester.tap(find.byType(IconButton));
    expect(taps, 1);
  });

  testWidgets('月头计数文本=onSurfaceVariant 全值（不再叠 alpha 0.7 调暗）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: MonthHeaderDelegate(ym: '2026年12月', count: 999),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    final ctx = tester.element(find.text('2026 · 12'));
    final count = tester.widget<Text>(find.text('999 张'));
    expect(count.textSpan!.style!.color, Theme.of(ctx).colorScheme.onSurfaceVariant);
  });
}
