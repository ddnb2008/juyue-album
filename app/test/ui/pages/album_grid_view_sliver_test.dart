import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/album/time_granularity.dart' as tg;
import 'package:juyue_album/features/classify/day_rows.dart'
    show DayRow, DaySection;
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show IngestController, IngestPhase, IngestState, ingestControllerProvider,
        mergedLibraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/ui/widgets/month_group.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:juyue_album/ui/widgets/albums_strip.dart';
import 'package:juyue_album/ui/widgets/memories_strip.dart';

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
  // T1b：网格类视图（瀑布/日/周/月/按目录列表）三根条随内容滚走，
  // 与 T1a 时间流同款；空库/加载态仍由外层 body Column 兜底。
  List<PhotoMeta> fakePhotos({String? dirName}) => [
        PhotoMeta(
          id: 'test1',
          path: '/storage/emulated/0/DCIM/test1.jpg',
          sha256: 'hash1',
          thumbPath: '/storage/emulated/0/DCIM/test1.jpg',
          exifTime: DateTime(2026, 10, 14),
          modality: MediaModality.photo,
          width: 1920,
          height: 1080,
          dirName: dirName,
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
          dirName: dirName,
        ),
      ];

  List<MonthSection<DaySection>> fakeGridDayRows(List<PhotoMeta> photos) => [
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

  Future<void> pumpAlbumPage(
    WidgetTester tester, {
    required FutureOr<List<PhotoMeta>> library,
    List<MonthSection<DaySection>>? gridDayRows,
    List<tg.YearSection<tg.AdaptiveWeekSection>>? weekRows,
    List<tg.YearSection<MonthSection<PhotoMeta>>>? monthRows,
    Map<String, Object> prefs = const {},
    IngestState? ingest,
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          permissionControllerProvider.overrideWith(
            () => FakePermissionController(),
          ),
          mergedLibraryProvider.overrideWith((ref) async => library),
          // 事件视图数据置空：本测试只断言网格类视图，避免触真实 DB。
          dayRowsProvider.overrideWith(
              (ref) async => const <MonthSection<DaySection>>[]),
          if (gridDayRows != null)
            tg.dayRowsProvider.overrideWith((ref) async => gridDayRows),
          visualVecsProvider.overrideWith((ref) async => const {}),
          if (weekRows != null)
            tg.adaptiveWeekRowsProvider.overrideWith((ref) async => weekRows),
          if (monthRows != null)
            tg.monthRowsProvider.overrideWith((ref) async => monthRows),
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

  Future<void> switchToGrid(WidgetTester tester) async {
    await tester.tap(find.text('网格'));
    for (int i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  // 三根条全库仅一份且都挂在 CustomScrollView 内（随内容滚走），
  // 且为前三个 sliver：状态条→回忆条→相册条。
  void expectStripsInsideScrollView(WidgetTester tester,
      {bool expectMonthGroupNext = false}) {
    // skipOffstage: false——三根条数据为空渲染零高 sliver，
    // 视口外的零高度 sliver 会被默认 finder 当 offstage 跳过。
    for (final t in [IngestStatusBar, MemoriesStrip, AlbumsStrip]) {
      expect(find.byType(t, skipOffstage: false), findsOneWidget,
          reason: '$t 应仅一份（不再钉在 body Column）');
      expect(
        find.ancestor(
            of: find.byType(t, skipOffstage: false),
            matching: find.byType(CustomScrollView, skipOffstage: false)),
        findsOneWidget,
        reason: '$t 应在滚动视图内（状态条钉在滚动视图顶部，条随内容滚走）',
      );
    }
    final scroll = tester.widget<CustomScrollView>(find.ancestor(
        of: find.byType(IngestStatusBar, skipOffstage: false),
        matching: find.byType(CustomScrollView, skipOffstage: false)));
    expect((scroll.slivers[0] as PinnedHeaderSliver).child,
        isA<IngestStatusBar>());
    expect((scroll.slivers[1] as SliverToBoxAdapter).child,
        isA<MemoriesStrip>(), reason: '回忆条应为第二个 sliver');
    expect((scroll.slivers[2] as SliverToBoxAdapter).child, isA<AlbumsStrip>(),
        reason: '相册条应为第三个 sliver');
    if (expectMonthGroupNext) {
      expect(scroll.slivers[3], isA<SliverMainAxisGroup>(),
          reason: '内容分组应紧跟三根条之后');
    }
  }

  group('T1b 网格类视图三根条随内容滚走', () {
    testWidgets('网格·日视图：三根条是子视图 CustomScrollView 的前三个 sliver',
        (tester) async {
      final photos = fakePhotos();
      await pumpAlbumPage(tester,
          library: photos, gridDayRows: fakeGridDayRows(photos));
      await switchToGrid(tester);

      expectStripsInsideScrollView(tester, expectMonthGroupNext: true);
    });

    testWidgets('网格·周视图：三根条在滚动视图内且不再钉 body', (tester) async {
      final photos = fakePhotos();
      await pumpAlbumPage(
        tester,
        library: photos,
        weekRows: [
          tg.YearSection(2026, [
            tg.AdaptiveWeekSection(
              '10月12日-10月18日',
              photos.length,
              [
                DaySection(
                  dayLabel: '10月14日 周二',
                  rows: [DayRow(photos: photos, clusterId: null)],
                  photoCount: photos.length,
                ),
              ],
            ),
          ]),
        ],
      );
      await switchToGrid(tester);
      await tester.tap(find.text('周'));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expectStripsInsideScrollView(tester);
    });

    testWidgets('网格·月视图：三根条在滚动视图内且不再钉 body', (tester) async {
      final photos = fakePhotos();
      await pumpAlbumPage(
        tester,
        library: photos,
        monthRows: [
          tg.YearSection(2026, [
            MonthSection<PhotoMeta>('2026年10月', photos),
          ]),
        ],
      );
      await switchToGrid(tester);
      await tester.tap(find.text('月'));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expectStripsInsideScrollView(tester);
    });

    testWidgets('网格·瀑布流：三根条在滚动视图内且月分组紧跟其后', (tester) async {
      final photos = fakePhotos();
      await pumpAlbumPage(
        tester,
        library: photos,
        monthRows: [
          tg.YearSection(2026, [
            MonthSection<PhotoMeta>('2026年10月', photos),
          ]),
        ],
      );
      await switchToGrid(tester);
      await tester.tap(find.byIcon(Icons.view_stream));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expectStripsInsideScrollView(tester, expectMonthGroupNext: true);
    });

    testWidgets('按目录列表（_GroupList）：三根条在滚动视图内且不再钉 body', (tester) async {
      final photos = fakePhotos(dirName: 'DCIM/Camera');
      await pumpAlbumPage(
        tester,
        library: photos,
        prefs: const {'advanced_grouping': true},
      );
      await tester.tap(find.text('按目录'));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expectStripsInsideScrollView(tester);
    });

    testWidgets('空库时网格视图三根条仍钉在 body（空态不变）', (tester) async {
      await pumpAlbumPage(
        tester,
        library: <PhotoMeta>[],
        // D-1：空态断言在对账落位后（真控制器首帧=中性）。
        ingest: const IngestState(
            reconciled: true, phase: IngestPhase.idle, hasLibrary: false),
      );
      await switchToGrid(tester);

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
  });
}
