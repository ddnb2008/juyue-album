library;

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/album/memories.dart';
import 'package:juyue_album/features/album/memories_display_state.dart';
import 'package:juyue_album/ui/pages/photo_grid_page.dart';
import 'package:juyue_album/ui/widgets/memories_strip.dart';

import '../helpers/db_kit.dart';

void main() {
  // 与 redesign 同款：每例重置日期读盘，防前例胶囊预置值污染后例展开态。
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('有回忆数据渲染横条与卡片', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async =>
            [MemoryGroup(1, [testPhotoMeta('a', exifTime: DateTime(2025, 10, 8))])]),
      ],
      child: const MaterialApp(home: Scaffold(body: MemoriesStrip())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('今日回忆'), findsOneWidget);
    expect(find.textContaining('1 年前的今天'), findsOneWidget);
  });

  testWidgets('同日命中：卡片不显示附近日期披露句', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async => [
              MemoryGroup(1, [testPhotoMeta('a', exifTime: DateTime(2025, 10, 8))])
            ]),
      ],
      child: const MaterialApp(home: Scaffold(body: MemoriesStrip())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('当天无照片，展示附近日期'), findsNothing);
  });

  testWidgets('回退命中：大卡显示逐字披露句', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async => [
              MemoryGroup(1,
                  [testPhotoMeta('a', exifTime: DateTime(2025, 10, 11))],
                  usedNearbyFallback: true)
            ]),
      ],
      child: const MaterialApp(home: Scaffold(body: MemoriesStrip())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('当天无照片，展示附近日期'), findsOneWidget);
  });

  testWidgets('回退命中：胶囊态同一句披露，口径与大卡一致', (tester) async {
    SharedPreferences.setMockInitialValues(
        {kMemoriesLastExpandedDateKey: memoryDateKey(DateTime.now())});
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async => [
              MemoryGroup(1,
                  [testPhotoMeta('a', exifTime: DateTime(2025, 10, 11))],
                  usedNearbyFallback: true)
            ]),
      ],
      child: const MaterialApp(home: Scaffold(body: MemoriesStrip())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('今日回忆 · 1 组'), findsOneWidget);
    expect(find.text('当天无照片，展示附近日期'), findsOneWidget);
  });

  testWidgets('回退组点进网格：AppBar 标题带披露，不冒充「N 年前的今天」',
      (tester) async {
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
          return Scaffold(
              appBar: AppBar(title: Text(captured!.title)),
              body: const Text('网格占位'));
        },
      ),
    ]);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async => [
              MemoryGroup(1,
                  [testPhotoMeta('a', exifTime: DateTime(2025, 10, 11))],
                  usedNearbyFallback: true)
            ]),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1 年前的今天'));
    await tester.pumpAndSettle();

    expect(captured, isNotNull);
    final title = captured!.title;
    expect(title, contains('当天无照片，展示附近日期'));
    expect(title, isNot('1 年前的今天'));
    expect(find.text(title), findsOneWidget); // AppBar 实渲染
  });

  testWidgets('无数据整条不渲染', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        memoriesProvider.overrideWith((ref) async => <MemoryGroup>[]),
      ],
      child: const MaterialApp(home: Scaffold(body: MemoriesStrip())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('今日回忆'), findsNothing);
  });
}
