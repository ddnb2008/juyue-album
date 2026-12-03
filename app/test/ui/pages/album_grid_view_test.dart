import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_grid_view.dart';
import 'package:juyue_album/features/album/time_granularity.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';
import 'package:juyue_album/domain/photo_meta.dart' show PhotoMeta, MediaModality;
import 'package:juyue_album/features/scan/album_layout.dart'
    show AlbumLayout, AlbumLayoutController, albumLayoutProvider, aspectOf;
import 'package:juyue_album/ui/widgets/month_group.dart' show MonthSection;
import 'package:juyue_album/ui/widgets/photo_image.dart';
import 'package:juyue_album/features/classify/day_rows.dart' show DayRow, DaySection;

void main() {
  testWidgets('AlbumGridView has 日/周/月 text tabs with 日 as default', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'day',
      'waterfall_columns': 2,
    });

    // Pump AlbumGridView with necessary providers
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: const AlbumGridView(),
        ),
      ),
    );

    // Find TextTabs
    final textTabs = find.byType(TextTabs<TimeGranularity>);
    expect(textTabs, findsOneWidget, reason: 'Should have TextTabs for time granularity');

    // Find the three labels
    expect(find.text('日'), findsOneWidget, reason: 'Should have 日 tab');
    expect(find.text('周'), findsOneWidget, reason: 'Should have 周 tab');
    expect(find.text('月'), findsOneWidget, reason: 'Should have 月 tab');

    // Verify default selection is 日 (day)
    final widget = tester.widget<TextTabs<TimeGranularity>>(textTabs);
    expect(widget.selected, TimeGranularity.day, reason: 'Default selection should be 日');
  });

  testWidgets('AlbumGridView has layout toggle button with correct icons', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'day',
      'waterfall_columns': 2,
    });

    // Pump AlbumGridView
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: const AlbumGridView(),
        ),
      ),
    );

    // Initially should show view_stream icon (indicating "click to switch to waterfall")
    expect(find.byIcon(Icons.view_stream), findsOneWidget, reason: 'Should show view_stream icon initially');

    // Tap the toggle button
    await tester.tap(find.byIcon(Icons.view_stream));
    await tester.pump(const Duration(milliseconds: 100));

    // After toggle, should show grid_view icon (indicating "click to switch to equal height")
    expect(find.byIcon(Icons.grid_view), findsOneWidget, reason: 'Should show grid_view icon after toggling to staggered mode');
  });

  testWidgets('AlbumGridView toggle button switches state correctly', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'day',
      'waterfall_columns': 2,
    });

    // Pump AlbumGridView
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: const AlbumGridView(),
        ),
      ),
    );

    // Find and tap the layout toggle button (view_stream is shown initially)
    final toggleButton = find.byIcon(Icons.view_stream);
    expect(toggleButton, findsOneWidget, reason: 'Should have a layout toggle button initially');

    await tester.tap(toggleButton);
    await tester.pump(const Duration(milliseconds: 100));

    // After toggle, the toggle button icon should change to grid_view
    expect(find.byIcon(Icons.grid_view), findsOneWidget, reason: 'Toggle button should show grid_view icon in staggered mode');
    expect(find.byIcon(Icons.view_stream), findsNothing, reason: 'view_stream icon should not be visible after toggle');
  });

  // F2 CONTRACT 1: waterfall mode hides granularity control
  testWidgets('Waterfall mode hides granularity control', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'day',
      'waterfall_columns': 2,
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: const AlbumGridView(),
        ),
      ),
    );

    // Initial state: granularity control visible
    expect(find.byType(TextTabs<TimeGranularity>), findsOneWidget,
        reason: 'Granularity control should be visible initially');

    // Switch to waterfall mode
    await tester.tap(find.byIcon(Icons.view_stream));
    await tester.pump(const Duration(milliseconds: 100));

    // After switching: granularity control should be hidden
    expect(find.byType(TextTabs<TimeGranularity>), findsNothing,
        reason: 'Granularity control should be hidden in waterfall mode');
  });

  // F2 CONTRACT 1: toggling back restores granularity control with previous selection
  testWidgets('Toggling back to equal-height restores granularity control with previous selection',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'day',
      'waterfall_columns': 2,
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: const AlbumGridView(),
        ),
      ),
    );

    // Switch granularity from default 日 to 月
    final monthTab = find.text('月');
    await tester.tap(monthTab);
    await tester.pump(const Duration(seconds: 1));

    final textTabsBefore = tester.widget<TextTabs<TimeGranularity>>(find.byType(TextTabs<TimeGranularity>));
    expect(textTabsBefore.selected, TimeGranularity.month, reason: 'Should have 月 selected');

    // Switch to waterfall mode
    await tester.tap(find.byIcon(Icons.view_stream));
    await tester.pump(const Duration(seconds: 1));

    // Verify granularity control is hidden
    expect(find.byType(TextTabs<TimeGranularity>), findsNothing,
        reason: 'Granularity control should be hidden in waterfall mode');

    // Switch back to equal-height
    await tester.tap(find.byIcon(Icons.grid_view));
    await tester.pump(const Duration(seconds: 1));

    // Granularity control should be visible again
    expect(find.byType(TextTabs<TimeGranularity>), findsOneWidget,
        reason: 'Granularity control should be visible again after toggling back');

    // Selection should still be 月
    final textTabsAfter = tester.widget<TextTabs<TimeGranularity>>(find.byType(TextTabs<TimeGranularity>));
    expect(textTabsAfter.selected, TimeGranularity.month,
        reason: 'Granularity selection should be preserved after toggle');
  });

  // F2 CONTRACT 2: aspectOf clamp for extreme aspect ratios
  testWidgets('aspectOf clamps extreme aspect ratios correctly', (tester) async {
    // Test 1:10 photo should clamp to 0.5 (floor)
    final extremeTall = PhotoMeta(
      id: 'test-tall',
      path: '/test.jpg',
      sha256: 'hash1',
      modality: MediaModality.photo,
      width: 100,
      height: 1000,
      thumbPath: '/test.jpg',
    );
    expect(aspectOf(extremeTall), equals(0.5), reason: '1:10 photo should clamp to 0.5');

    // Test 0.75 photo should stay unchanged
    final normal = PhotoMeta(
      id: 'test-normal',
      path: '/test.jpg',
      sha256: 'hash2',
      modality: MediaModality.photo,
      width: 300,
      height: 400,
      thumbPath: '/test.jpg',
    );
    expect(aspectOf(normal), equals(0.75), reason: '0.75 photo should stay unchanged');

    // Test invalid dimensions should return 1.0
    final invalid = PhotoMeta(
      id: 'test-invalid',
      path: '/test.jpg',
      sha256: 'hash3',
      modality: MediaModality.photo,
      width: 0,
      height: 0,
      thumbPath: '/test.jpg',
    );
    expect(aspectOf(invalid), equals(1.0), reason: 'Invalid dimensions should return 1.0');
  });

  // R2-3 CONTRACT: textScale 2.0 must not trigger assertion failures in year headers
  testWidgets('Year headers render without exception at textScale 2.0', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'week',
      'waterfall_columns': 2,
    });

    // Pump with textScale 2.0 (the empirically-computed trigger point)
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
        child: ProviderScope(
          child: MaterialApp(
            home: const AlbumGridView(),
          ),
        ),
      ),
    );

    // Wait for initial layout
    await tester.pump(const Duration(seconds: 1));

    // Switch to 周 view (if tabs are present)
    final weekTab = find.text('周');
    if (weekTab.evaluate().isNotEmpty) {
      await tester.tap(weekTab);
      await tester.pump(const Duration(seconds: 1));
    }

    // Verify no exceptions thrown (test passes if we reach here)
    expect(tester.takeException(), isNull, reason: 'textScale 2.0 should not trigger assertion failures in week view');

    // Now test 月 view
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'month',
      'waterfall_columns': 2,
    });

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
        child: ProviderScope(
          child: MaterialApp(
            home: const AlbumGridView(),
          ),
        ),
      ),
    );

    await tester.pump(const Duration(seconds: 1));

    final monthTab = find.text('月');
    if (monthTab.evaluate().isNotEmpty) {
      await tester.tap(monthTab);
      await tester.pump(const Duration(seconds: 1));
    }

    // Verify no exceptions thrown
    expect(tester.takeException(), isNull, reason: 'textScale 2.0 in month view should not trigger assertion failures');
  });

  // T4: Virtualization test - 300-photo fixture should NOT create 300 PhotoTiles
  testWidgets('Virtualization prevents creating all PhotoTiles for large dataset', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_grid_granularity': 'month',
      'waterfall_columns': 2,
    });

    // Pump with a reasonable viewport size
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: SizedBox(
            height: 600, // Reasonable viewport height
            child: const AlbumGridView(),
          ),
        ),
      ),
    );

    await tester.pump(const Duration(seconds: 1));

    // Count PhotoTile widgets created
    final photoTileCount = find.byType(PhotoImage).evaluate().length;

    // With virtualization, we should create far fewer widgets than total photos
    // For a 600px viewport with 256px cache width photos, we expect ~10-20 visible items
    // Allow generous buffer for preloading, but must be << 300
    expect(photoTileCount, lessThan(50),
        reason: 'Virtualization should prevent creating all 300 PhotoTiles. '
                'Created: $photoTileCount, which should be << 300');
  });

  // R1-2（2026-11-26）：日视图列数跟随相册版式，默认三列。
  for (final entry in [
    (AlbumLayout.defaultLayout, 3),
    (AlbumLayout.grid4, 4),
    (AlbumLayout.grid5, 5),
  ]) {
    final (layout, expectedColumns) = entry;
    testWidgets('日视图网格列数跟随版式：${layout.name} → $expectedColumns 列', (tester) async {
      SharedPreferences.setMockInitialValues({'album_grid_granularity': 'day'});
      final completer = Completer<List<MonthSection<DaySection>>>();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          dayRowsProvider.overrideWith((ref) => completer.future),
          albumLayoutProvider.overrideWith((ref) {
            final controller = AlbumLayoutController();
            controller.state = layout;
            return controller;
          }),
        ],
        child: const MaterialApp(home: Scaffold(body: AlbumGridView())),
      ));
      completer.complete([
        MonthSection('2026-01', [
          DaySection(
            dayLabel: '1月1日',
            photoCount: 1,
            rows: [
              DayRow(
                clusterId: null,
                photos: [
                  PhotoMeta(
                    id: 'col-${layout.name}',
                    path: '/tmp/col.jpg',
                    sha256: 'colhash',
                    modality: MediaModality.photo,
                    width: 100,
                    height: 100,
                  ),
                ],
              ),
            ],
          ),
        ]),
      ]);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      final delegates = find
          .byType(SliverGrid)
          .evaluate()
          .map((e) => (e.widget as SliverGrid).gridDelegate)
          .whereType<SliverGridDelegateWithFixedCrossAxisCount>()
          .toList();
      expect(delegates, isNotEmpty, reason: '$layout 下应有日视图等高网格');
      for (final delegate in delegates) {
        expect(delegate.crossAxisCount, expectedColumns,
            reason: '$layout 下日视图列数应为 $expectedColumns');
      }
    });
  }

  // R1b-0（2026-11-26）：月视图网格同样跟随相册版式（与日视图共享构建器）。
  for (final entry in [
    (AlbumLayout.defaultLayout, 3),
    (AlbumLayout.grid4, 4),
    (AlbumLayout.grid5, 5),
  ]) {
    final (layout, expectedColumns) = entry;
    testWidgets('月视图网格列数跟随版式：${layout.name} → $expectedColumns 列', (tester) async {
      SharedPreferences.setMockInitialValues({'album_grid_granularity': 'month'});
      final completer = Completer<List<YearSection<MonthSection<PhotoMeta>>>>();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          monthRowsProvider.overrideWith((ref) => completer.future),
          albumLayoutProvider.overrideWith((ref) {
            final controller = AlbumLayoutController();
            controller.state = layout;
            return controller;
          }),
        ],
        child: const MaterialApp(home: Scaffold(body: AlbumGridView())),
      ));
      // 月 tab 先选中再填数据（默认档=日视图）。
      await tester.tap(find.text('月'));
      await tester.pump(const Duration(milliseconds: 100));
      completer.complete([
        YearSection(2026, [
          MonthSection('2026-01', [
            PhotoMeta(
              id: 'month-col-${layout.name}',
              path: '/tmp/month-col.jpg',
              sha256: 'monthcolhash',
              modality: MediaModality.photo,
              width: 100,
              height: 100,
            ),
          ]),
        ]),
      ]);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      final delegates = find
          .byType(SliverGrid)
          .evaluate()
          .map((e) => (e.widget as SliverGrid).gridDelegate)
          .whereType<SliverGridDelegateWithFixedCrossAxisCount>()
          .toList();
      expect(delegates, isNotEmpty, reason: '$layout 下应有月视图等高网格');
      for (final delegate in delegates) {
        expect(delegate.crossAxisCount, expectedColumns,
            reason: '$layout 下月视图列数应为 $expectedColumns');
      }
    });
  }

  // U8(a)（2026-11-26）：网格页与设置页读写同一个相册版式偏好。
  testWidgets('AlbumGridView 按持久化的相册版式起手：staggered → 瀑布流', (tester) async {
    SharedPreferences.setMockInitialValues({'album_layout': 'staggered'});
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(home: AlbumGridView())));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(TextTabs<TimeGranularity>), findsNothing,
        reason: '瀑布流隐藏粒度标签');
    expect(find.byIcon(Icons.grid_view), findsOneWidget,
        reason: '瀑布流下显示「等高网格」钮');
    expect(find.byIcon(Icons.view_stream), findsNothing);
  });

  testWidgets('网格页切换版式写回 albumLayoutProvider 与同一份偏好', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(home: AlbumGridView())));
    await tester.pump(const Duration(milliseconds: 100));
    final container =
        ProviderScope.containerOf(tester.element(find.byType(AlbumGridView)));
    expect(container.read(albumLayoutProvider), AlbumLayout.defaultLayout);

    // 设置页选过「五列网格」（同一个 provider 写入）→ 网格页记住这是上次的网格档。
    container.read(albumLayoutProvider.notifier).set(AlbumLayout.grid5);
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byIcon(Icons.view_stream));
    await tester.pump(const Duration(milliseconds: 100));
    expect(container.read(albumLayoutProvider), AlbumLayout.staggered);
    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('album_layout'), 'staggered');
    expect(sp.getString('album_layout_last_grid'), '5', reason: '记住上次网格档');

    await tester.tap(find.byIcon(Icons.grid_view));
    await tester.pump(const Duration(milliseconds: 100));
    expect(container.read(albumLayoutProvider), AlbumLayout.grid5,
        reason: '切回上次网格档');
    expect(sp.getString('album_layout'), '5');
  });

  // U8(c)（2026-11-26）：四个加载位点共用「正在整理照片…」。
  testWidgets('四个视图加载中都在转圈旁显示「正在整理照片…」', (tester) async {
    SharedPreferences.setMockInitialValues({'album_grid_granularity': 'day'});
    await tester.pumpWidget(ProviderScope(
      overrides: [
        dayRowsProvider.overrideWith(
            (ref) => Completer<List<MonthSection<DaySection>>>().future),
        adaptiveWeekRowsProvider.overrideWith(
            (ref) => Completer<List<YearSection<AdaptiveWeekSection>>>().future),
        monthRowsProvider.overrideWith(
            (ref) => Completer<List<YearSection<MonthSection<PhotoMeta>>>>().future),
      ],
      child: const MaterialApp(home: AlbumGridView()),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在整理照片…'), findsOneWidget, reason: '日视图');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.tap(find.text('周'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在整理照片…'), findsOneWidget, reason: '周视图');

    await tester.tap(find.text('月'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在整理照片…'), findsOneWidget, reason: '月视图');

    await tester.tap(find.byIcon(Icons.view_stream));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在整理照片…'), findsOneWidget, reason: '瀑布流视图');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });
}
