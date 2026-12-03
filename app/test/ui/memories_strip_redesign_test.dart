/// 批B T2：回忆条三态重设计回归锁（memories_strip_redesign_test）。
/// 旧形态（描边盒/56px 小方图/ListView.separated）禁复辟 + 三态状态机 +
/// 卡片导航 + 封面降级。既有 memories_strip_test.dart 保持零改动且必须绿。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/album/memories.dart';
import 'package:juyue_album/features/album/memories_display_state.dart';
import 'package:juyue_album/ui/pages/photo_grid_page.dart';
import 'package:juyue_album/ui/widgets/memories_strip.dart';

import '../helpers/db_kit.dart';
import '../helpers/ui_kit.dart' show kTinyPng;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  MemoryGroup groupOf(int yearsAgo, int count, {String? thumbPath}) =>
      MemoryGroup(yearsAgo,
          List.generate(count, (i) => testPhotoMeta('g${yearsAgo}_$i', thumbPath: thumbPath)));

  List<MemoryGroup> threeGroups() =>
      [groupOf(2, 18), groupOf(1, 3), groupOf(3, 2)];

  /// 固定视口 392×872@1.0：viewportFraction 判定确定化（people_page_test 习惯）。
  void fixViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(392, 872);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> pumpStrip(WidgetTester tester, List<MemoryGroup> groups,
      {Key? stripKey}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [memoriesProvider.overrideWith((ref) async => groups)],
      child: MaterialApp(home: Scaffold(body: MemoriesStrip(key: stripKey))),
    ));
    await tester.pumpAndSettle();
  }

  double stripHeight(WidgetTester tester) =>
      tester.getSize(find.byType(MemoriesStrip)).height;

  Future<String?> readKey() async =>
      (await SharedPreferences.getInstance())
          .getString(kMemoriesLastExpandedDateKey);

  String todayKey() => memoryDateKey(DateTime.now());

  testWidgets('展开态：212 高/卡 112x168/渐变/旧描边盒不复辟/文案齐全', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, threeGroups());

    expect(stripHeight(tester), 212);
    expect(find.text('今日回忆'), findsOneWidget);
    expect(find.text('2 年前的今天'), findsOneWidget);
    expect(find.text('18 张'), findsOneWidget);
    expect(find.byTooltip('收起'), findsOneWidget);
    // 3 组时可见+缓存页各建一卡（≥1 即形态在位）。
    expect(
      find.byWidgetPredicate(
          (w) => w is SizedBox && w.width == 112 && w.height == 168),
      findsWidgets,
    );
    expect(
      find.byWidgetPredicate((w) =>
          w is DecoratedBox &&
          (w.decoration as BoxDecoration).gradient is LinearGradient),
      findsWidgets,
    );
    // 旧形态 1dp 描边盒（Container+BoxDecoration.border）禁复辟。
    expect(
      find.byWidgetPredicate((w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration as BoxDecoration).border != null),
      findsNothing,
    );
  });

  testWidgets('PageView itemCount == groups.length，每页右距 8（3 组）', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, threeGroups());

    final pv = tester.widget<PageView>(find.byType(PageView));
    final delegate = pv.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 3);
    expect(
      find.byWidgetPredicate(
          (w) => w is Padding && w.padding == const EdgeInsets.only(right: 8)),
      findsWidgets,
    );
  });

  testWidgets('单组：无右距无空白尾页，itemCount==1', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, [groupOf(1, 2)]);

    final pv = tester.widget<PageView>(find.byType(PageView));
    final delegate = pv.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 1);
    expect(
      find.byWidgetPredicate(
          (w) => w is Padding && w.padding == const EdgeInsets.only(right: 8)),
      findsNothing,
    );
  });

  testWidgets('胶囊态：同日预置 → 40 高 + 单行入口', (tester) async {
    fixViewport(tester);
    SharedPreferences.setMockInitialValues(
        {kMemoriesLastExpandedDateKey: todayKey()});
    await pumpStrip(tester, threeGroups());

    expect(stripHeight(tester), 40);
    expect(find.text('今日回忆 · 3 组'), findsOneWidget);
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    expect(find.byTooltip('展开今日回忆'), findsOneWidget);
    expect(find.text('今日回忆'), findsNothing);
  });

  testWidgets('空键冷启 → 展开 + 日期键写入；二次 pump 不重写', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, threeGroups());

    expect(find.text('今日回忆'), findsOneWidget);
    expect(await readKey(), todayKey());

    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(await readKey(), todayKey());
  });

  testWidgets('点收起 → 40dp 胶囊', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, threeGroups());

    await tester.tap(find.byTooltip('收起'));
    await tester.pumpAndSettle();

    expect(stripHeight(tester), 40);
    expect(find.text('今日回忆 · 3 组'), findsOneWidget);
  });

  testWidgets('点胶囊 → 重展开且日期键不被改写', (tester) async {
    fixViewport(tester);
    SharedPreferences.setMockInitialValues(
        {kMemoriesLastExpandedDateKey: todayKey()});
    await pumpStrip(tester, threeGroups());

    await tester.tap(find.byTooltip('展开今日回忆'));
    await tester.pumpAndSettle();

    expect(stripHeight(tester), 212);
    expect(find.text('今日回忆'), findsOneWidget);
    expect(await readKey(), todayKey());
  });

  testWidgets('收起后换新 strip 实例 → 仍胶囊（重开不复活当日首展）', (tester) async {
    fixViewport(tester);
    SharedPreferences.setMockInitialValues(
        {kMemoriesLastExpandedDateKey: todayKey()});
    await pumpStrip(tester, threeGroups());

    await tester.tap(find.byTooltip('展开今日回忆'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('收起'));
    await tester.pumpAndSettle();

    // 新实例（新 state 重读盘）：同日 → 仍胶囊，不重展开。
    await pumpStrip(tester, threeGroups(), stripKey: UniqueKey());
    expect(stripHeight(tester), 40);
    expect(find.text('今日回忆 · 3 组'), findsOneWidget);
  });

  testWidgets('0 组 → 整条隐藏且日期键不写', (tester) async {
    fixViewport(tester);
    await pumpStrip(tester, <MemoryGroup>[]);

    expect(find.text('今日回忆'), findsNothing);
    expect(await readKey(), isNull);
  });

  testWidgets('同日预置 + invalidate memoriesProvider → 仍胶囊（autoDispose 陷阱锁）',
      (tester) async {
    fixViewport(tester);
    SharedPreferences.setMockInitialValues(
        {kMemoriesLastExpandedDateKey: todayKey()});
    await pumpStrip(tester, threeGroups());
    expect(find.text('今日回忆 · 3 组'), findsOneWidget);

    final container =
        ProviderScope.containerOf(tester.element(find.byType(MemoriesStrip)));
    container.invalidate(memoriesProvider);
    await tester.pumpAndSettle();

    expect(find.text('今日回忆 · 3 组'), findsOneWidget);
    expect(find.text('今日回忆'), findsNothing);
  });

  testWidgets('卡 tap → albumGrid 全组 photoIds/browse/中文标题；收起不导航', (tester) async {
    fixViewport(tester);
    PhotoGridArgs? captured;
    final router = GoRouter(initialLocation: '/', routes: [
      GoRoute(
        path: '/',
        name: 'home',
        builder: (_, _) => const Scaffold(body: MemoriesStrip()),
      ),
      GoRoute(
        path: '/grid',
        name: 'albumGrid',
        builder: (_, s) {
          captured = s.extra as PhotoGridArgs?;
          return const Scaffold(body: Text('网格占位'));
        },
      ),
    ]);
    final ids = List.generate(5, (i) => 'nav_$i');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider
            .overrideWith((ref) async => [MemoryGroup(2, ids.map((id) => testPhotoMeta(id)).toList())]),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();

    // 收起钮不导航。
    await tester.tap(find.byTooltip('收起'));
    await tester.pumpAndSettle();
    expect(captured, isNull);

    // 重开再点卡：全组 id 而非 take(3)。
    await tester.tap(find.byTooltip('展开今日回忆'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 年前的今天'));
    await tester.pumpAndSettle();

    expect(captured, isNotNull);
    expect(captured!.title, '2 年前的今天');
    expect(captured!.mode, PhotoGridMode.browse);
    expect(captured!.photoIds, ids);
  });

  testWidgets('封面走 thumbPath（kTinyPng 落盘 → Image.file 渲染）', (tester) async {
    fixViewport(tester);
    final tmp = Directory.systemTemp.createTempSync('mem_cover_ok');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final f = File('${tmp.path}/t.png')..writeAsBytesSync(kTinyPng);

    await pumpStrip(tester, [groupOf(1, 2, thumbPath: f.path)]);

    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('封面缺失（thumbPath null + path 不存在）→ 占位渲染，无异常', (tester) async {
    fixViewport(tester);
    // 先清镜像缓存：前序用例失败加载的 completer 残留会让同进程后续
    // 解析拿不到错误回放（实测跨用例污染），清后 errorBuilder 才可达。
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    await pumpStrip(tester, [groupOf(1, 2)]);

    // errorBuilder 走真实异步 IO（fake 时钟不推进）：轮询 runAsync 让文件
    // 错误落地再 settle 出占位。
    for (var i = 0;
        i < 8 && find.byIcon(Icons.image_outlined).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
    }

    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
  });
}

