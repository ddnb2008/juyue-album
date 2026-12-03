import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/album_layout.dart';
import 'package:juyue_album/features/classify/day_rows.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/ui/widgets/month_group.dart';
import 'package:juyue_album/ui/widgets/skeletons.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:juyue_album/ui/widgets/albums_strip.dart';
import 'package:juyue_album/ui/widgets/memories_strip.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _FakeIngest extends IngestController {
  _FakeIngest(this.initial);
  final IngestState initial;
  @override
  IngestState build() => initial;
  @override
  void ensureAutoSync() {}
}

void main() {
  // T1a：三根条（状态条/回忆条/相册条）去钉死 + 分组标签行上移 AppBar.bottom。
  List<PhotoMeta> fakePhotos() => [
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
      ];

  List<MonthSection<DaySection>> fakeDayRows(List<PhotoMeta> photos) => [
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

  Future<void> pumpAlbum(WidgetTester tester,
      {FutureOr<List<PhotoMeta>>? library,
      List<MonthSection<DaySection>>? dayRows,
      IngestState? ingest}) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          permissionControllerProvider.overrideWith(
            () => FakePermissionController(),
          ),
          if (library != null)
            mergedLibraryProvider.overrideWith((ref) async => library),
          if (dayRows != null)
            dayRowsProvider.overrideWith((ref) async => dayRows),
          if (ingest != null)
            ingestControllerProvider.overrideWith(() => _FakeIngest(ingest)),
        ],
        child: const MaterialApp(
          home: AlbumPage(),
        ),
      ),
    );
    // 异步 provider 解析完再断言。
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  group('T1a 分组标签行上移 AppBar.bottom', () {
    testWidgets('TextTabs 渲染在 AppBar 内（bottom 槽）', (tester) async {
      await pumpAlbum(tester);

      final tabs = find.byType(TextTabs<GroupBy>);
      expect(tabs, findsOneWidget, reason: '分组标签行应存在且唯一');
      expect(
        find.ancestor(
            of: tabs, matching: find.byType(AppBar)),
        findsOneWidget,
        reason: '分组标签行应位于 AppBar.bottom（不再钉在 body 顶部）',
      );
    });

    testWidgets('在 AppBar 内点「网格」仍可切换分组', (tester) async {
      await pumpAlbum(tester);

      await tester.tap(find.text('网格'));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      final tabs =
          tester.widget<TextTabs<GroupBy>>(find.byType(TextTabs<GroupBy>));
      expect(tabs.selected, GroupBy.grid, reason: '点击后选中态应切到网格');
    });
  });

  group('T1a 事件视图三根条随内容滚走', () {
    testWidgets('有数据时状态条钉顶、回忆/相册条随内容滚走',
        (tester) async {
      final photos = fakePhotos();
      await pumpAlbum(tester,
          library: photos, dayRows: fakeDayRows(photos));

      // 事件视图主体渲染出来了（月粘性分组存在）。
      expect(find.byType(SliverMainAxisGroup), findsWidgets);

      // 三根条都挂在 _DayRowsView 的 CustomScrollView 内（随内容滚动）。
      // skipOffstage: false——本测试环境三根条数据为空渲染零高 sliver，
      // 视口外的零高度 sliver 会被默认 finder 当 offstage 跳过。
      for (final t in [IngestStatusBar, MemoriesStrip, AlbumsStrip]) {
        expect(
          find.ancestor(
              of: find.byType(t, skipOffstage: false),
              matching: find.byType(CustomScrollView, skipOffstage: false)),
          findsOneWidget,
          reason: '$t 应在 _DayRowsView 的 CustomScrollView 内（且仅一份，不再钉在 body）',
        );
      }

      // 且是前三个 sliver：状态条→回忆条→相册条→月粘性分组。
      final scroll = tester.widget<CustomScrollView>(find.ancestor(
          of: find.byType(IngestStatusBar, skipOffstage: false),
          matching: find.byType(CustomScrollView, skipOffstage: false)));
      expect((scroll.slivers[0] as PinnedHeaderSliver).child,
          isA<IngestStatusBar>());
      expect((scroll.slivers[1] as SliverToBoxAdapter).child,
          isA<MemoriesStrip>(), reason: '回忆条应为第二个 sliver');
      expect((scroll.slivers[2] as SliverToBoxAdapter).child, isA<AlbumsStrip>(),
          reason: '相册条应为第三个 sliver');
      expect(scroll.slivers[3], isA<SliverMainAxisGroup>(),
          reason: '月分组应紧跟三根条之后（粘性头保持）');
    });

    testWidgets('空库时三根条仍钉在 body（空态不变）', (tester) async {
      await pumpAlbum(
        tester,
        library: <PhotoMeta>[],
        // D-1：空态断言需在对账落位后进行（真控制器首帧=中性）。
        ingest: const IngestState(
            reconciled: true, phase: IngestPhase.idle, hasLibrary: false),
      );

      expect(find.text('库为空'), findsOneWidget, reason: '空态文案不变');
      expect(find.byType(IngestStatusBar), findsOneWidget);
      expect(
        find.ancestor(
            of: find.byType(IngestStatusBar),
            matching: find.byType(SliverToBoxAdapter)),
        findsNothing,
        reason: '空库时状态条不应进入滚动 sliver（仍由 body Column 兜底）',
      );
    });

    testWidgets('加载态（首扫骨架）时三根条仍钉在 body（加载态不变）', (tester) async {
      // 永不完成的 Future = 加载中。
      await pumpAlbum(tester, library: Completer<List<PhotoMeta>>().future);

      expect(find.byType(SkeletonGrid), findsOneWidget, reason: '加载态骨架不变');
      expect(find.byType(IngestStatusBar), findsOneWidget);
      expect(
        find.ancestor(
            of: find.byType(IngestStatusBar),
            matching: find.byType(SliverToBoxAdapter)),
        findsNothing,
        reason: '加载态时状态条不应进入滚动 sliver',
      );
    });

    // R1b-1（2026-11-26）：加载骨架列数=相册版式默认三列；瀑布态无网格列数也回落三列。
    testWidgets('加载骨架列数跟随版式默认档（三列），瀑布态回落同档', (tester) async {
      for (final layout in [AlbumLayout.defaultLayout, AlbumLayout.staggered]) {
        SharedPreferences.setMockInitialValues({
          'album_layout': layout.toStorageString,
        });
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              permissionControllerProvider.overrideWith(
                () => FakePermissionController(),
              ),
              mergedLibraryProvider.overrideWith(
                (ref) => Completer<List<PhotoMeta>>().future,
              ),
            ],
            child: const MaterialApp(home: AlbumPage()),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));

        final delegates = find
            .byType(GridView)
            .evaluate()
            .map((e) => (e.widget as GridView).gridDelegate)
            .whereType<SliverGridDelegateWithFixedCrossAxisCount>()
            .toList();
        expect(delegates, isNotEmpty, reason: '$layout 加载态应有网格骨架');
        for (final delegate in delegates) {
          expect(delegate.crossAxisCount, 3,
              reason: '$layout 下骨架应为默认三列');
        }
      }
    });
  });

  group('热修：扫描进度条钉顶（PinnedHeaderSliver）', () {
    testWidgets('扫描中滚动到深处后状态条仍在视口顶部', (tester) async {
      // 30 个日节 × 2 张照片，足够撑出可滚内容。
      final photos = fakePhotos();
      final sections = [
        for (int i = 0; i < 30; i++)
          DaySection(
            dayLabel: '10月${i + 1}日 周二',
            rows: [DayRow(photos: photos, clusterId: 'c$i')],
          ),
      ];
      final months = [MonthSection<DaySection>('2026年10月', sections)];
      await pumpAlbum(
        tester,
        library: photos,
        dayRows: months,
        ingest: const IngestState(
            phase: IngestPhase.scanning, done: 10, total: 100),
      );

      // scanning 有常转 spinner，不能 pumpAndSettle，用定步 pump。
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      // 滚到 1500px 深处（改钉顶前状态条早已滚出视口）。
      final scrollFinder = find.ancestor(
          of: find.byType(IngestStatusBar),
          matching: find.byType(CustomScrollView));
      final scrollable = tester.state<ScrollableState>(
          find.descendant(
              of: scrollFinder, matching: find.byType(Scrollable)).first);
      scrollable.position.jumpTo(1500);
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      final r = tester.getRect(find.byType(IngestStatusBar));
      expect(r.top, greaterThanOrEqualTo(0), reason: '钉顶不越出视口上沿');
      expect(r.top, lessThan(200), reason: '钉在视口顶部附近');
      expect(find.textContaining('正在入库'), findsOneWidget);
    });
  });
}
