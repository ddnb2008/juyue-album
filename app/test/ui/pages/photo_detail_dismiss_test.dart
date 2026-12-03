// T8 查看器下滑关闭：fling-down pop / 放大态不 pop / 横滑翻页不受影响
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_view/photo_view_gallery.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';

import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  GoRouter makeRouter() => GoRouter(
        initialLocation: '/home',
        routes: [
          GoRoute(
            path: '/home',
            builder: (_, _) => Scaffold(
              body: Center(
                child: Builder(
                  builder: (context) => FilledButton(
                    onPressed: () => context.push('/photo/p1'),
                    child: const Text('打开照片'),
                  ),
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/photo/:id',
            builder: (_, state) =>
                PhotoDetailPage(photoId: state.pathParameters['id']!),
          ),
        ],
      );

  Future<void> pumpViewer(WidgetTester tester) async {
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      libraryProvider.overrideWith((ref) => Future.value(db.photoMeta.listAll())),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: makeRouter()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开照片'));
    await tester.pumpAndSettle();
  }

  testWidgets('未放大下滑甩动关闭查看器回首页', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1').copyWith(width: 1080, height: 1920));
    await pumpViewer(tester);
    expect(find.byType(PhotoDetailPage), findsOneWidget);

    // 竖直下甩（速度远超 700 阈值）
    await tester.fling(
        find.byType(PhotoViewGallery), const Offset(0, 300), 2000.0);
    await tester.pumpAndSettle();

    expect(find.byType(PhotoDetailPage), findsNothing);
    expect(find.text('打开照片'), findsOneWidget);
  });

  testWidgets('放大态下滑甩动不关闭查看器', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1').copyWith(width: 1080, height: 1920));
    await pumpViewer(tester);

    // 双指捏合放大（photo_view 多指即接手 → scale>contained → zoomedIn）
    final center = tester.getCenter(find.byType(PhotoViewGallery));
    final g1 = await tester.startGesture(center - const Offset(60, 0));
    final g2 = await tester.startGesture(center + const Offset(60, 0));
    await g1.moveBy(const Offset(-100, 0));
    await g2.moveBy(const Offset(100, 0));
    await tester.pump(const Duration(milliseconds: 100));
    await g1.up();
    await g2.up();
    await tester.pumpAndSettle();

    // 放大后下滑甩动：不得触发关闭
    await tester.fling(
        find.byType(PhotoViewGallery), const Offset(0, 300), 2000.0);
    await tester.pumpAndSettle();

    expect(find.byType(PhotoDetailPage), findsOneWidget);
  });

  testWidgets('横滑甩动仍翻页不触发关闭', (tester) async {
    // exif 新→旧相册序：p1 在前，p2 在后
    db.photoMeta
        .upsert(testPhotoMeta('p1', exifTime: DateTime(2026, 7, 15)).copyWith(width: 1080, height: 1920));
    db.photoMeta
        .upsert(testPhotoMeta('p2', exifTime: DateTime(2026, 7, 14)).copyWith(width: 1080, height: 1920));
    await pumpViewer(tester);

    await tester.fling(
        find.byType(PhotoViewGallery), const Offset(-300, 0), 2000.0);
    await tester.pumpAndSettle();

    expect(find.byType(PhotoDetailPage), findsOneWidget);
    // 翻到第二张：顶栏标题变为 p2.jpg
    expect(find.text('p2.jpg'), findsOneWidget);
  });
}
