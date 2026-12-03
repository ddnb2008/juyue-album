import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/album_layout.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/photo_grid_page.dart';
import 'package:juyue_album/ui/widgets/photo_detail_context.dart';
import '../helpers/ui_kit.dart' show kTinyPng;

/// 测试内固定版式：真 controller 的 load() 读不到 SP 时回退默认档，直接注入避免竞态。
class _FixedLayoutController extends AlbumLayoutController {
  _FixedLayoutController(AlbumLayout layout) : super() {
    state = layout;
  }

  @override
  Future<void> load() async {}
}

void main() {
  late Directory tmp;
  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('photo_grid_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    for (var i = 0; i < 3; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
  });

  tearDown(() {
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  GoRoute gridRoute() => GoRoute(
        path: '/grid',
        name: 'photoGrid',
        builder: (_, s) {
          final a = s.extra! as PhotoGridArgs;
          return PhotoGridPage(
              title: a.title,
              photoIds: a.photoIds,
              mode: a.mode,
              onConfirmDelete: a.onConfirmDelete,
              onSelectionChanged: a.onSelectionChanged,
              initialSelectedIds: a.initialSelectedIds);
        },
      );

  GoRouter makeRouter() => GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
              path: '/',
              builder: (_, s) =>
                  const Scaffold(body: Center(child: Text('主页占位')))),
          GoRoute(
            path: '/photo-view/:id',
            name: 'photoView',
            builder: (_, s) =>
                Scaffold(body: Center(child: Text('detail:${s.pathParameters['id']}'))),
          ),
          gridRoute(),
        ],
      );

  Future<void> pumpApp(WidgetTester tester, GoRouter router) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
  }

  testWidgets('复核模式：默认全选 + 切换钮翻转计数（T19）', (tester) async {
    final router = makeRouter();
    await pumpApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '清理复核',
            photoIds: const ['p0', 'p1', 'p2'],
            mode: PhotoGridMode.review,
            onConfirmDelete: (_) {}));
    await tester.pumpAndSettle();

    expect(find.text('清理复核'), findsOneWidget);
    expect(find.text('已选 3/3 张'), findsOneWidget);
    expect(find.text('软删 3 张（可恢复）'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);

    await tester.tap(find.text('取消全选'));
    await tester.pump();
    expect(find.text('已选 0/3 张'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull); // 0 张禁用

    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('已选 3/3 张'), findsOneWidget);
  });

  testWidgets('复核模式：点单元格反选，确认条回调勾选子集并返回（T19）', (tester) async {
    final got = <List<String>>[];
    final router = makeRouter();
    await pumpApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '清理复核',
            photoIds: const ['p0', 'p1', 'p2'],
            mode: PhotoGridMode.review,
            onConfirmDelete: got.add));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('grid-cell-p2')));
    await tester.pump();
    expect(find.text('已选 2/3 张'), findsOneWidget);
    expect(find.text('软删 2 张（可恢复）'), findsOneWidget);

    await tester.tap(find.text('软删 2 张（可恢复）'));
    await tester.pumpAndSettle();
    expect(got, [
      ['p0', 'p1']
    ]);
    expect(find.text('主页占位'), findsOneWidget); // 已 pop 回上一页
  });

  testWidgets('浏览模式：只读点图进详情，无复核控件（T19）', (tester) async {
    final router = makeRouter();
    await pumpApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '最近照片',
            photoIds: const ['p0', 'p1', 'p2'],
            mode: PhotoGridMode.browse));
    await tester.pumpAndSettle();

    expect(find.textContaining('软删'), findsNothing);
    expect(find.text('全选'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('grid-cell-p0')));
    await tester.pumpAndSettle();
    expect(find.text('detail:p0'), findsOneWidget);
  });

  testWidgets('浏览模式点图 push 携 extra：ids=photoIds、initialIndex=点中位次（R2-3）',
      (tester) async {
    final extras = <PhotoDetailContext?>[];
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
            path: '/',
            builder: (_, s) =>
                const Scaffold(body: Center(child: Text('主页占位')))),
        GoRoute(
          path: '/photo-view/:id',
          name: 'photoView',
          builder: (_, s) {
            extras.add(s.extra as PhotoDetailContext?);
            return Scaffold(
                body: Center(child: Text('detail:${s.pathParameters['id']}')));
          },
        ),
        gridRoute(),
      ],
    );
    await pumpApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '最近照片',
            photoIds: const ['p0', 'p1', 'p2'],
            mode: PhotoGridMode.browse));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('grid-cell-p1')));
    await tester.pumpAndSettle();

    expect(find.text('detail:p1'), findsOneWidget);
    expect(extras, hasLength(1));
    expect(extras.single, isNotNull);
    expect(extras.single!.ids, ['p0', 'p1', 'p2']);
    expect(extras.single!.initialIndex, 1);
  });

  Future<void> pumpStaggeredApp(WidgetTester tester, GoRouter router) async {
    container.dispose();
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      albumLayoutProvider.overrideWith(
          (ref) => _FixedLayoutController(AlbumLayout.staggered)),
    ]);
    await pumpApp(tester, router);
  }

  /// 32d5950 曾推 branch-0 嵌套路由致真机 shell 空白（device-round-4 FAIL），顶层路由修复须设备复测（P4）。
  testWidgets('瀑布流浏览态：点单元格进详情且 extra 携带本网格上下文（F2）',
      (tester) async {
    final extras = <PhotoDetailContext?>[];
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
            path: '/',
            builder: (_, s) =>
                const Scaffold(body: Center(child: Text('主页占位')))),
        GoRoute(
          path: '/photo-view/:id',
          name: 'photoView',
          builder: (_, s) {
            extras.add(s.extra as PhotoDetailContext?);
            return Scaffold(
                body: Center(child: Text('detail:${s.pathParameters['id']}')));
          },
        ),
        gridRoute(),
      ],
    );
    await pumpStaggeredApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '瀑布流相册',
            photoIds: const ['p0', 'p1', 'p2'],
            mode: PhotoGridMode.browse));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('staggered-cell-p1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('staggered-cell-p1')));
    await tester.pumpAndSettle();

    expect(find.text('detail:p1'), findsOneWidget);
    expect(extras, hasLength(1));
    expect(extras.single!.ids, ['p0', 'p1', 'p2']);
    expect(extras.single!.initialIndex, 1);
  });

  testWidgets('瀑布流复核态：点单元格仍切换勾选并回传（F2）', (tester) async {
    final got = <List<String>>[];
    final router = makeRouter();
    await pumpStaggeredApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '清理复核',
            photoIds: const ['p0'],
            mode: PhotoGridMode.review,
            onConfirmDelete: (_) {},
            onSelectionChanged: got.add));
    await tester.pumpAndSettle();

    expect(find.text('已选 1/1 张'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('staggered-cell-p0')));
    await tester.pump();

    expect(find.text('已选 0/1 张'), findsOneWidget);
    expect(got.last, isEmpty);
    expect(find.text('detail:p0'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('staggered-cell-p0')));
    await tester.pump();
    expect(got.last, ['p0']);
  });

  testWidgets('review 模式 toggle/全选回传 onSelectionChanged，initialSelectedIds 注入初值',
      (tester) async {
    final got = <List<String>>[];
    final router = makeRouter();
    await pumpApp(tester, router);
    router.pushNamed('photoGrid',
        extra: PhotoGridArgs(
            title: '清理复核',
            photoIds: const ['p1', 'p2'],
            mode: PhotoGridMode.review,
            initialSelectedIds: const ['p1'],
            onConfirmDelete: (_) {},
            onSelectionChanged: got.add));
    await tester.pumpAndSettle();

    // 初值注入：p1 选中、p2 未选（非全选态 → 按钮显示「全选」）
    expect(got, isEmpty); // 初值不主动回传
    expect(find.text('全选'), findsOneWidget); // 非全选态
    await tester.tap(find.byKey(const ValueKey('grid-cell-p2')));
    await tester.pump();
    expect(got.last, containsAll(['p1', 'p2'])); // p2 补选
    expect(find.text('取消全选'), findsOneWidget); // 全选态
    await tester.tap(find.text('取消全选'));
    await tester.pump();
    expect(got.last, isEmpty);
    expect(find.text('全选'), findsOneWidget); // 回到非全选态
  });
}
