// B1 批：网格 tab 四视图照片瓦片点按链路——此前 _PhotoTile 只渲染
// PhotoImage（无 onTap/InkWell/Hero/Semantics），整 tab 照片点击零响应。
// 本文件锁三点：Hero+Semantics 结构在位、非选择模式 tap 进详情路由、
// 选择模式 tap 切选中（与 album_page._PhotoTile 同 idiom）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/album_grid_view.dart';
import 'package:juyue_album/ui/pages/album_page.dart'
    show selectionModeProvider, selectedIdsProvider;
import 'package:juyue_album/ui/widgets/photo_image.dart';

import '../../helpers/db_kit.dart';

Future<ProviderContainer> _pumpGrid(WidgetTester tester,
    {required AppDatabase db, required GoRouter router, bool selection = false}) async {
  SharedPreferences.setMockInitialValues({});
  final container = ProviderContainer(overrides: [
    appDatabaseProvider.overrideWith((ref) async => db),
  ]);
  container.read(selectionModeProvider.notifier).state = selection;

  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp.router(routerConfig: router),
  ));

  // 等数据异步落地（DB provider + 各条带 provider）。
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    if (find.byType(PhotoImage).evaluate().isNotEmpty) break;
  }
  return container;
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  tearDown(() => db.close());

  testWidgets('瓦片结构锁：Hero(photo-<id>) + Semantics(button) 在位',
      (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (_, _) =>
              const Scaffold(body: AlbumGridView()), // 生产由 home_shell Scaffold 承载
        ),
      GoRoute(path: '/photo/:id', builder: (_, _) => const Text('detail-page')),
    ]);

    await _pumpGrid(tester, db: db, router: router);

    final heroes = tester.widgetList<Hero>(find.byType(Hero));
    expect(heroes.map((h) => h.tag), contains('photo-p1'),
        reason: '瓦片应挂 Hero(photo-<id>)（详情页 hero 过渡锚）');
    final semis = tester.widgetList<Semantics>(
        find.ancestor(of: find.byType(Hero), matching: find.byType(Semantics)));
    expect(semis.any((s) => s.properties.button ?? false), isTrue,
        reason: '瓦片应有 button 语义（此前裸 PhotoImage 无可达性角色）');
  });

  testWidgets('非选择模式 tap 瓦片进详情路由（此前零响应）', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (_, _) =>
              const Scaffold(body: AlbumGridView()), // 生产由 home_shell Scaffold 承载
        ),
      GoRoute(path: '/photo/:id', builder: (_, _) => const Text('detail-page')),
    ]);

    await _pumpGrid(tester, db: db, router: router);
    expect(find.text('detail-page'), findsNothing);

    await tester.tap(find.byType(PhotoImage).first);
    await tester.pumpAndSettle();

    expect(find.text('detail-page'), findsOneWidget,
        reason: 'tap 瓦片应走 /photo/<id> 详情路由');
  });

  testWidgets('选择模式 tap 瓦片切选中（不导航）', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (_, _) =>
              const Scaffold(body: AlbumGridView()), // 生产由 home_shell Scaffold 承载
        ),
      GoRoute(path: '/photo/:id', builder: (_, _) => const Text('detail-page')),
    ]);

    final container =
        await _pumpGrid(tester, db: db, router: router, selection: true);

    await tester.tap(find.byType(PhotoImage).first);
    await tester.pumpAndSettle();

    expect(container.read(selectedIdsProvider), {'p1'});
    expect(find.text('detail-page'), findsNothing,
        reason: '选择模式下 tap 只切选中，不进详情');
  });
}
