import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/features/classify/day_rows.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/ui/widgets/month_group.dart';
import 'package:juyue_album/ui/widgets/albums_strip.dart';
import 'package:juyue_album/features/album/user_albums_provider.dart';
import 'package:juyue_album/ui/widgets/skeletons.dart';

void main() {
  group('按事件视图胶片/网格切换', () {
    testWidgets('默认为胶片模式（横向 ListView），点击切换后变为 GridView', (tester) async {
      SharedPreferences.setMockInitialValues({});

      final photos = _createFakePhotos();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            permissionControllerProvider.overrideWith(
              () => FakePermissionController(),
            ),
            mergedLibraryProvider.overrideWith(
              (ref) async => photos,
            ),
            dayRowsProvider.overrideWith(
              (ref) async => _createFakeDayRows(),
            ),
          ],
          child: const MaterialApp(
            home: AlbumPage(),
          ),
        ),
      );

      // Pump a few frames to let async providers resolve
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      // Should find ListView in _RowStrip (horizontal film strip)
      final listViews = find.byType(ListView);
      expect(listViews, findsWidgets, reason: '默认应为胶片模式（横向 ListView）');

      // At least one ListView should have horizontal scroll direction
      final horizontalList = tester.widgetList<ListView>(listViews)
          .where((lv) =>
              lv.scrollDirection == Axis.horizontal &&
              lv.shrinkWrap == false)
          .toList();
      expect(horizontalList, isNotEmpty,
          reason: '应找到横向滚动的 ListView（胶片模式）');

      // Find toggle button (should have grid_view_outlined icon)
      final toggleButton = find.byIcon(Icons.grid_view_outlined);
      expect(toggleButton, findsWidgets, reason: '应找到切换按钮');

      // Tap the toggle button
      await tester.tap(toggleButton.first);
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      // Now should find GridView with crossAxisCount 3
      final gridView = find.byType(GridView);
      expect(gridView, findsWidgets, reason: '切换后应为网格模式（GridView）');

      final grid = tester.widget<GridView>(gridView.first);
      expect(grid.shrinkWrap, isTrue, reason: 'GridView 应 shrinkWrap');
      expect(grid.gridDelegate, isA<SliverGridDelegateWithFixedCrossAxisCount>(),
          reason: 'GridView 应有固定列数');
      final delegate = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(delegate.crossAxisCount, equals(3), reason: 'GridView 应为 3 列');
    });

    testWidgets('后台版本 bump 重查期间 strips 不重钉回 Column 顶（stripsInBody skipLoadingOnReload）', (tester) async {
      SharedPreferences.setMockInitialValues({});

      final photos = _createFakePhotos();
      var slow = false;
      var loads = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            permissionControllerProvider.overrideWith(
              () => FakePermissionController(),
            ),
            mergedLibraryProvider.overrideWith((ref) async {
              // 生产接线：后台整理 bump libraryVersionProvider → mergedLibrary 重查。
              ref.watch(libraryVersionProvider);
              loads++;
              if (slow) {
                await Future<void>.delayed(const Duration(milliseconds: 500));
              }
              return photos;
            }),
            // AlbumsStrip 有数据才渲染（空库时零高度收起）——供料让它真实可见。
            userAlbumsProvider.overrideWith(
              (ref) async => [('ua_001', '旅行', '/path/cover.jpg', 1)],
            ),
            dayRowsProvider.overrideWith(
              (ref) async => _createFakeDayRows(),
            ),
          ],
          child: const MaterialApp(
            home: AlbumPage(),
          ),
        ),
      );

      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      // 非空库 → stripsInBody=false，strips 作为 sliver 进滚动视图。
      final stripsInScroll = find.ancestor(
        of: find.byType(AlbumsStrip),
        matching: find.byType(CustomScrollView),
      );
      expect(stripsInScroll, findsOneWidget,
          reason: '初始非空库 strips 应在滚动视图内');

      slow = true;
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AlbumPage)),
      );
      container.read(libraryVersionProvider.notifier).bump();
      await tester.pump(); // 重查启动（慢速 500ms）

      // 慢速重查期间：stripsInBody 保持 data 分支（旧数据非空）→
      // strips 不重钉回 Column 顶（不带旗时 Column 顶+滚动体各一份=两份），
      // 网格也不闪骨架。
      expect(find.byType(SkeletonGrid), findsNothing,
          reason: '重查期间网格应保留旧内容（.when 已带旗）');
      expect(find.byType(AlbumsStrip), findsOneWidget,
          reason: '重查期间 strips 原位保留：不重钉回 Column 顶出现第二份');

      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      // 重查真实发生（loads==2）且完成后 strips 仍在滚动视图内。
      expect(loads, 2, reason: 'bump 必须真实触发一次重查，否则本测试空转');
      expect(
        find.ancestor(
          of: find.byType(AlbumsStrip),
          matching: find.byType(CustomScrollView),
        ),
        findsOneWidget,
      );
    });
  });
}


// Helper to create minimal test photos
List<PhotoMeta> _createFakePhotos() {
  return [
    PhotoMeta(
      id: 'test1',
      path: '/storage/emulated/0/DCIM/test1.jpg',
      sha256: 'hash1',
      thumbPath: '/storage/emulated/0/DCIM/test1.jpg',
      exifTime: DateTime(2026, 10, 14),
      modality: MediaModality.photo,
      width: 1920,
      height: 1080,
    ),
    PhotoMeta(
      id: 'test2',
      path: '/storage/emulated/0/DCIM/test2.jpg',
      sha256: 'hash2',
      thumbPath: '/storage/emulated/0/DCIM/test2.jpg',
      exifTime: DateTime(2026, 10, 14),
      modality: MediaModality.photo,
      width: 1080,
      height: 1920,
    ),
    PhotoMeta(
      id: 'test3',
      path: '/storage/emulated/0/DCIM/test3.jpg',
      sha256: 'hash3',
      thumbPath: '/storage/emulated/0/DCIM/test3.jpg',
      exifTime: DateTime(2026, 10, 14),
      modality: MediaModality.photo,
      width: 1200,
      height: 1600,
    ),
  ];
}

// Helper to create minimal test data
List<MonthSection<DaySection>> _createFakeDayRows() {
  final photos = _createFakePhotos();
  return [
    MonthSection<DaySection>(
      '2026年10月',
      [
        DaySection(
          dayLabel: '10月14日 周二',
          rows: [
            DayRow(photos: photos, clusterId: 'cluster1'),
          ],
        ),
      ],
    ),
  ];
}