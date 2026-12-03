// 设计 #15 任务2：周 tab 自适应粒度渲染 widget 契约。
// 稀疏=逐天 DayBlock 自带日头；密集=区间外层头 + 7 DayBlock + 无 SliverGrid；
// 切 tab 回顶/粗细节勾选/瀑布流回归。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/album/time_granularity.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show mergedLibraryProvider;
import 'package:juyue_album/ui/pages/album_grid_view.dart';
import 'package:juyue_album/ui/pages/album_page.dart'
    show DayBlock, selectedIdsProvider, selectionModeProvider, visualVecsProvider;
import 'package:juyue_album/ui/widgets/month_group.dart';
import 'package:juyue_album/ui/widgets/section_header.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

List<PhotoMeta> photosOf(int count, {List<int>? days}) => [
      for (var i = 0; i < count; i++)
        PhotoMeta(
          id: 'p$i',
          path: '/test/p$i.jpg',
          sha256: 'hash$i',
          modality: MediaModality.photo,
          exifTime: DateTime(2026, 10, days == null ? 14 : days[i % days.length]),
        ),
    ];

Future<void> pumpGrid(
  WidgetTester tester, {
  required List<PhotoMeta> photos,
  required ProviderContainer container,
}) async {
  SharedPreferences.setMockInitialValues({
    'album_grid_granularity': 'week',
    'waterfall_columns': 2,
  });
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: const MaterialApp(home: Scaffold(body: AlbumGridView())),
  ));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

ProviderContainer containerFor(List<PhotoMeta> photos) => ProviderContainer(
      overrides: [
        mergedLibraryProvider.overrideWith((ref) async => photos),
        visualVecsProvider.overrideWith((ref) async => const {}),
        adaptiveWeekRowsProvider
            .overrideWith((ref) async => buildAdaptiveWeekRows(photos, {})),
        monthRowsProvider.overrideWith((ref) async => [
              YearSection(2026, [MonthSection<PhotoMeta>('2026年10月', photos)]),
            ]),
        dayRowsProvider.overrideWith((ref) async => []),
      ],
    );

void main() {
  testWidgets('稀疏周：DayBlock 自带日头，无外层区间头', (tester) async {
    final photos = photosOf(2);
    await pumpGrid(tester, photos: photos, container: containerFor(photos));

    expect(find.byType(DayBlock), findsOneWidget);
    expect(find.text('10月14日'), findsNothing,
        reason: '稀疏节不出区间外层头（日期仅以 DayBlock 日头形式呈现）');
    expect(find.byType(SectionHeader), findsNothing);
    expect(find.textContaining(' · 2 张'), findsOneWidget);
  });

  testWidgets('密集周：区间头 + 7 DayBlock + 无 SliverGrid + 照片语义标签',
      (tester) async {
    final photos = photosOf(120, days: [12, 13, 14, 15, 16, 17, 18]);
    await pumpGrid(tester, photos: photos, container: containerFor(photos));

    expect(find.text('10月12日-10月18日'), findsOneWidget);
    expect(find.text('120 张'), findsOneWidget);
    expect(find.byType(DayBlock, skipOffstage: false), findsNWidgets(7));
    expect(find.byType(SliverGrid), findsNothing,
        reason: '周 tab 不再固定三方图');
    expect(find.bySemanticsLabel(RegExp(r'^照片 ')), findsWidgets);
  });

  testWidgets('切 月→周（滚动 1500px 后）：无异常且滚动回 0', (tester) async {
    final photos = photosOf(120, days: [12, 13, 14, 15, 16, 17, 18]);
    final container = containerFor(photos);
    await pumpGrid(tester, photos: photos, container: container);

    ScrollPosition mainPosition() => tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    mainPosition().jumpTo(1500);
    await tester.pump();

    await tester.tap(find.text('月'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.tap(find.text('周'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.takeException(), isNull);
    expect(mainPosition().pixels, 0);
  });

  testWidgets('粗节勾选：整节所有 id 进 selectedIds', (tester) async {
    final dense = photosOf(120, days: [12, 13, 14, 15, 16, 17, 18]);
    final container = containerFor(dense);
    await pumpGrid(tester, photos: dense, container: container);
    container.read(selectionModeProvider.notifier).state = true;
    await tester.pump();

    await tester.tap(find.byIcon(Icons.check_circle_outline).first);
    await tester.pump();
    expect(container.read(selectedIdsProvider),
        dense.map((p) => p.id).toSet());
  });

  testWidgets('细粒度 DayBlock 勾选：只含当天 id', (tester) async {
    final sparse = photosOf(2);
    final container = containerFor(sparse);
    await pumpGrid(tester, photos: sparse, container: container);
    container.read(selectionModeProvider.notifier).state = true;
    await tester.pump();

    await tester.tap(find.byIcon(Icons.check_circle_outline).first);
    await tester.pump();
    expect(container.read(selectedIdsProvider), {'p0', 'p1'});
  });

  testWidgets('瀑布流回归：SliverMasonryGrid 在，粒度 tab 消失', (tester) async {
    final photos = photosOf(2);
    await pumpGrid(tester, photos: photos, container: containerFor(photos));

    await tester.tap(find.byIcon(Icons.view_stream));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SliverMasonryGrid), findsWidgets);
    expect(find.byType(TextTabs<TimeGranularity>), findsNothing);
  });
}
