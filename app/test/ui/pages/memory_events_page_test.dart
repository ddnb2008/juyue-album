/// F1：回忆窗目标页按事件语义行版式回归锁。
/// 锁三件事：日头+横排行（非方格网）、点图带全组详情上下文（跨天索引正确）、
/// 披露标题原样上屏。数据源镜像 adaptiveWeekRowsProvider 但按组 id 收窄。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/app/router.dart' show router;
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, mergedLibraryProvider;
import 'package:juyue_album/ui/pages/photo_grid_page.dart'
    show PhotoGridArgs, PhotoGridMode;
import 'package:juyue_album/ui/pages/album_page.dart' show visualVecsProvider;
import 'package:juyue_album/ui/pages/memory_events_page.dart';
import 'package:juyue_album/ui/widgets/photo_detail_context.dart';
import 'package:juyue_album/ui/widgets/section_header.dart' show CountPill;

import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  tearDown(() => db.close());

  List<String> seed({DateTime? d2}) {
    // 两天三簇：id 序故意打乱，验证「row-local index → group-wide index」映射。
    final photos = [
      testPhotoMeta('g0', exifTime: DateTime(2025, 10, 8, 10)),
      testPhotoMeta('g1', exifTime: DateTime(2025, 10, 8, 9)),
      testPhotoMeta('s0', exifTime: DateTime(2025, 10, 8, 8)),
      testPhotoMeta('g2', exifTime: d2 ?? DateTime(2025, 10, 7, 10)),
      testPhotoMeta('g3', exifTime: d2 ?? DateTime(2025, 10, 7, 9)),
    ];
    for (final p in photos) {
      db.photoMeta.upsert(p);
    }
    for (final e in {
      'g0': 'c1',
      'g1': 'c1',
      'g2': 'c2',
      'g3': 'c2',
    }.entries) {
      db.db.execute(
          'INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, 0.9)',
          [e.key, e.value]);
    }
    return photos.map((p) => p.id).toList();
  }

  /// 共享 fail-fast Flutter error hook（框架测试同 idiom）：任何 async 期异常
  /// 直接置位，断言末尾检查，避免错误被 pump 吞成「看似通过」。
  Object? asyncError;
  setUp(() {
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exception is! TestFailure) asyncError ??= details.exception;
      previous?.call(details);
    };
    addTearDown(() => FlutterError.onError = previous);
  });

  Future<ProviderContainer> pumpPage(
    WidgetTester tester, {
    required GoRouter router,
    Object? dbError,
  }) async {
    final container = ProviderContainer(overrides: [
      if (dbError != null)
        appDatabaseProvider.overrideWith((ref) async => throw dbError)
      else ...[
        appDatabaseProvider.overrideWith((ref) async => db),
        mergedLibraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
      ],
      visualVecsProvider.overrideWith((ref) async => const {}),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.textContaining('月').evaluate().isNotEmpty) break;
    }
    return container;
  }

  GoRouter routerFor(
    void Function(PhotoDetailContext? ctx, String id) onDetail, {
    List<String> ids = const ['g0', 'g1', 's0', 'g2', 'g3'],
    String title = '1 年前的今天（当天无照片，展示附近日期）',
  }) =>
      GoRouter(initialLocation: '/memory', routes: [
        GoRoute(
          path: '/memory',
          builder: (_, _) => MemoryEventsPage(title: title, photoIds: ids),
        ),
        GoRoute(
          path: '/photo/:id',
          name: 'photoDetail',
          builder: (_, s) {
            onDetail(s.extra as PhotoDetailContext?, s.pathParameters['id']!);
            return const Scaffold(body: Text('detail-page'));
          },
        ),
      ]);

  testWidgets('按事件版式：日头+语义横排行，非方格网，披露标题原样上屏',
      (tester) async {
    seed();
    await pumpPage(tester, router: routerFor((_, _) {}));

    // 两天两节 + 多日区间头（SectionHeader），日头逐节渲染。
    expect(find.text('1 年前的今天（当天无照片，展示附近日期）'), findsOneWidget);
    // 披露句必须在正文节头逐字可读，不得被区间标题顶掉。
    expect(
      find.text('10月7日-10月8日 · 1 年前的今天（当天无照片，展示附近日期）'),
      findsOneWidget,
    );
    expect(find.byType(CountPill), findsWidgets);
    expect(find.textContaining('10月8日'), findsWidgets);
    expect(find.textContaining('10月7日'), findsWidgets);
    expect(find.byType(ListView), findsWidgets); // 横排行
    expect(find.byType(GridView), findsNothing);
    expect(find.byType(SliverGrid), findsNothing);
    expect(find.byType(MemoryEventsPage), findsOneWidget);
    expect(asyncError, isNull, reason: '异步期不得吞入框架异常');
  });

  testWidgets('窄屏正文头整句换行，披露不溢出', (tester) async {
    seed();
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await pumpPage(tester, router: routerFor((_, _) {}));

    final header = find.text(
        '10月7日-10月8日 · 1 年前的今天（当天无照片，展示附近日期）');
    expect(header, findsOneWidget);
    final size = tester.getSize(header);
    expect(size.width, lessThan(320), reason: '窄屏下整句必须在可用宽度内换行');
    expect(tester.takeException(), isNull);
    expect(asyncError, isNull);
  });

  testWidgets('点第二行瓦片：详情 ids=全组序，initialIndex=组wide 索引', (tester) async {
    seed();
    PhotoDetailContext? captured;
    String? tappedId;
    final router = routerFor((ctx, id) {
      captured = ctx;
      tappedId = id;
    });
    await pumpPage(tester, router: router);

    // 第二行的 g3：group-wide index=4，不是行内 index=1。
    await tester.tap(find.byKey(const ValueKey('memory-tile-g3')));
    await tester.pumpAndSettle();

    expect(tappedId, 'g3');
    expect(captured, isNotNull);
    expect(captured!.ids, ['g0', 'g1', 's0', 'g2', 'g3']);
    expect(captured!.initialIndex, 4);
    expect(find.text('detail-page'), findsOneWidget);
    expect(asyncError, isNull);
  });

  testWidgets('组内照片缺失（软删）→ 不造伪行，空页显示空态', (tester) async {
    await pumpPage(tester, router: routerFor((_, _) {}));

    expect(find.text('库为空'), findsOneWidget);
    expect(find.byType(ListView), findsNothing);
    expect(find.byType(GridView), findsNothing);
    expect(asyncError, isNull);
  });

  testWidgets('合并隐藏成员：不渲染也不进详情左右滑集', (tester) async {
    seed();
    // 与 album-merge s2 的 skipMap 同形：g3 被折进 g0。
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'g3', keepId: 'g0', stage: 's2'),
    ]);
    PhotoDetailContext? captured;
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      mergedLibraryProvider.overrideWith((ref) async {
        final all = db.photoMeta.listAll();
        return all.where((m) => m.id != 'g3').toList();
      }),
      visualVecsProvider.overrideWith((ref) async => const {}),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: routerFor((ctx, _) => captured = ctx)),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('memory-tile-g3')), findsNothing);
    expect(find.byKey(const ValueKey('memory-tile-g0')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('memory-tile-g2')));
    await tester.pumpAndSettle();
    expect(captured, isNotNull);
    expect(captured!.ids, ['g0', 'g1', 's0', 'g2'],
        reason: '隐藏成员 g3 不得进组级详情集，index 按过滤后展示序');
    expect(captured!.initialIndex, 3);
    expect(asyncError, isNull);
  });

  testWidgets('库打开失败 → DbErrorScreen 带中文重试入口', (tester) async {
    await pumpPage(tester,
        router: routerFor((_, _) {}), dbError: StateError('资料库损坏'));

    expect(find.text('资料库打不开'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(asyncError, isNull);
  });

  test('MemoryEventsKey：同序即同实例不重取，异序即异键', () async {
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      mergedLibraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
      visualVecsProvider.overrideWith((ref) async => const {}),
    ]);
    addTearDown(container.dispose);
    final source = ['a', 'b'];
    final first = MemoryEventsKey(source);
    final same = MemoryEventsKey(['a', 'b']);
    final reordered = MemoryEventsKey(['b', 'a']);
    source.add('c'); // 防御性拷贝：外部改表不影响 key。

    expect(first, same);
    expect(first.hashCode, same.hashCode);
    expect(first, isNot(reordered));
    expect(first.photoIds, ['a', 'b']);
    final firstState = container.read(memoryDayRowsProvider(first));
    expect(identical(firstState, container.read(memoryDayRowsProvider(same))), isTrue);
    expect(identical(firstState, container.read(memoryDayRowsProvider(reordered))), isFalse);
  });

  testWidgets('生产 router 的 albumGrid 命名路由 builder → MemoryEventsPage',
      (tester) async {
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      mergedLibraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
      visualVecsProvider.overrideWith((ref) async => const {}),
    ]);
    addTearDown(container.dispose);

    // 从生产路由配置读取 albumGrid 的真实 path 与 builder，不重造 builder。
    final shell = router.configuration.routes
        .whereType<StatefulShellRoute>()
        .single;
    final album = shell.branches.first.routes.whereType<GoRoute>().single;
    final grid = album.routes.whereType<GoRoute>()
        .singleWhere((r) => r.name == 'albumGrid');
    final fullPath = '${album.path}${grid.path.startsWith('/') ? '' : '/'}${grid.path}';
    final args = PhotoGridArgs(
      title: '1 年前的今天（当天无照片，展示附近日期）',
      photoIds: const ['g0'],
      mode: PhotoGridMode.browse,
    );
    // 命名路由 + 生产配置的 builder；与 memories_strip 卡片的 pushNamed 同形。
    final testRouter = GoRouter(initialLocation: '/', routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => const Scaffold(body: Text('home')),
      ),
      GoRoute(
        path: fullPath,
        name: grid.name,
        builder: grid.builder,
      ),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: testRouter),
    ));
    expect(find.text('home'), findsOneWidget);
    testRouter.pushNamed('albumGrid', extra: args);
    await tester.pumpAndSettle();

    expect(find.byType(MemoryEventsPage), findsOneWidget,
        reason: '生产配置的 albumGrid builder 应落到回忆事件页');
    final page = tester.widget<MemoryEventsPage>(find.byType(MemoryEventsPage));
    expect(page.title, args.title);
    expect(page.photoIds, args.photoIds);
    expect(asyncError, isNull);
  });

}
