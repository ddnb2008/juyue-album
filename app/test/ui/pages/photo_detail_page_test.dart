import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryProvider, libraryVersionProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';
import 'package:juyue_album/ui/widgets/photo_detail_context.dart';

import '../../helpers/db_kit.dart';

/// 最小合法 PNG，与 map_page_test.dart 同款字节夹具。
final Uint8List tinyPng = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('photo_detail_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  Future<void> pumpPage(WidgetTester tester, String photoId) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        libraryProvider.overrideWith((ref) async {
          return db.photoMeta.listAll();
        }),
      ],
      child: MaterialApp(home: PhotoDetailPage(photoId: photoId)),
    ));
    await tester.pumpAndSettle();
  }

  group('PhotoDetailPage heart toggle', () {
    testWidgets('shows filled heart icon when photo is favorite', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('test_photo', isFavorite: true));
      await pumpPage(tester, 'test_photo');

      // Find filled heart icon
      expect(find.byIcon(Icons.favorite), findsOneWidget);
    });

    testWidgets('shows empty heart icon when photo is not favorite', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('test_photo', isFavorite: false));
      await pumpPage(tester, 'test_photo');

      // Find empty heart icon
      expect(find.byIcon(Icons.favorite_border), findsOneWidget);
    });

    testWidgets('F3: 原图 Provider 跨 rebuild 复用，缓存不重复解码', (tester) async {
      final cache = PaintingBinding.instance.imageCache;
      cache.clear();
      cache.clearLiveImages();
      addTearDown(() {
        cache.clear();
        cache.clearLiveImages();
      });

      db.photoMeta.upsert(testPhotoMeta('test_photo').copyWith(width: 1080, height: 1920));
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        libraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: PhotoDetailPage(
                photoId: 'test_photo',
                context: const PhotoDetailContext(ids: ['test_photo']),
                originBytesLoader: () async => tinyPng)),
      ));
      await tester.pumpAndSettle();

      final imageFinder = find.byWidgetPredicate(
          (w) => w is Image && w.image is ResizeImage);
      expect(imageFinder, findsOneWidget, reason: '原图 Image 必须已挂载');
      final provider = tester.widget<Image>(imageFinder).image;
      await tester.runAsync(
          () => precacheImage(provider, tester.element(imageFinder)));
      await tester.pumpAndSettle();

      final before = cache.currentSizeBytes;
      expect(before, greaterThan(0), reason: '原图字节必须先成功解码入缓存');
      // 触发页面 setState 重建：点心形收藏钮（与详情页真实 rebuild 同路径）。
      await tester.tap(find.byIcon(Icons.favorite_border));
      await tester.pumpAndSettle();
      expect(cache.currentSizeBytes, before,
          reason: 'rebuild 后应复用同一 MemoryImage 实例，禁止重复解码');
      expect(find.byWidgetPredicate(
          (w) => w is Image && w.image is ResizeImage), findsOneWidget);
    });

    testWidgets('S15: 信息行用类别中文文案，内容指纹值保留可复制', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('test_photo',
          thumbPath: '/tmp/test_photo.jpg').copyWith(width: 1080, height: 1920));
      await pumpPage(tester, 'test_photo');

      await tester.tap(find.byTooltip('详细信息'));
      await tester.pumpAndSettle();
      expect(find.text('内容指纹\n（用于查重）'), findsOneWidget);
      expect(find.text('图像特征码'), findsOneWidget);
      expect(find.text('拍摄时间'), findsOneWidget);
      expect(find.textContaining('长宽比'), findsOneWidget);
      expect(find.text('sha256'), findsNothing);
      expect(find.text('pHash'), findsNothing);
      expect(find.text('库内 ID'), findsNothing);
      expect(find.text('OCR 文本'), findsNothing,
          reason: '术语标签不再上屏');
    });

    // S12（2026-11-26）：标签列 104dp 装不下 12 个全角字符 → 括注换行。
    group('S12 详情信息表「内容指纹」标签', () {
      const label = '内容指纹\n（用于查重）';

      Future<void> openSheet(WidgetTester tester) async {
        db.photoMeta.upsert(testPhotoMeta('test_photo', thumbPath: '/tmp/test_photo.jpg'));
        await pumpPage(tester, 'test_photo');
        await tester.tap(find.byTooltip('详细信息'));
        await tester.pumpAndSettle();
      }

      /// 硬换行必分行：每行一个 TextBox；LTR 左缘为 0，right 即行宽。
      List<TextBox> labelLines(WidgetTester tester) => tester
          .renderObject<RenderParagraph>(find.text(label))
          .getBoxesForSelection(
              TextSelection(baseOffset: 0, extentOffset: label.length));

      testWidgets('文本比例 1.0：标签恰两行，每行都在 104dp 标签列内', (tester) async {
        await openSheet(tester);
        final lines = labelLines(tester);
        expect(lines.length, 2, reason: '内容指纹 / （用于查重）各占一行');
        expect(lines.every((l) => l.right <= 104), isTrue,
            reason: '行宽 ${lines.map((l) => l.right).toList()}');
      });

      testWidgets('文本比例 1.3：标签仍两行且不超 104dp', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 1.3;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await openSheet(tester);
        final lines = labelLines(tester);
        expect(lines.length, 2);
        expect(lines.every((l) => l.right <= 104), isTrue,
            reason: '行宽 ${lines.map((l) => l.right).toList()}');
      });
    });

    testWidgets('tapping heart toggles favorite status', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('test_photo', isFavorite: false));
      await pumpPage(tester, 'test_photo');

      // Verify initial state
      expect(find.byIcon(Icons.favorite_border), findsOneWidget);
      expect(db.photoMeta.findById('test_photo')?.isFavorite, false);

      // Tap the heart button
      await tester.tap(find.byIcon(Icons.favorite_border));
      await tester.pumpAndSettle();

      // Verify favorite status changed in DB
      expect(db.photoMeta.findById('test_photo')?.isFavorite, true);

      // Verify icon changed
      expect(find.byIcon(Icons.favorite), findsOneWidget);
    });

    testWidgets('F2: toggling heart bumps libraryVersion', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('test_photo', isFavorite: false));

      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async {
            return db.photoMeta.listAll();
          }),
        ],
      );

      // Capture initial version
      final initialVersion = container.read(libraryVersionProvider);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: PhotoDetailPage(photoId: 'test_photo')),
      ));
      await tester.pumpAndSettle();

      // Tap the heart button
      await tester.tap(find.byIcon(Icons.favorite_border));
      await tester.pumpAndSettle();

      // Verify libraryVersion was bumped
      final newVersion = container.read(libraryVersionProvider);
      expect(newVersion, equals(initialVersion + 1));
    });
  });

  group('PhotoDetailPage slideshow mode', () {
    testWidgets('shows play button when multiple photos available', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('photo1'));
      db.photoMeta.upsert(testPhotoMeta('photo2'));
      await pumpPage(tester, 'photo1');

      // Find play button
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    });

    testWidgets('hides play button when only one photo available', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('single_photo'));
      await pumpPage(tester, 'single_photo');

      // Play button should not exist
      expect(find.byIcon(Icons.play_arrow), findsNothing);
    });

    testWidgets('tapping play starts slideshow and shows pause button', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('photo1'));
      db.photoMeta.upsert(testPhotoMeta('photo2'));
      await pumpPage(tester, 'photo1');

      // Tap play button
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pumpAndSettle();

      // Should show pause button
      expect(find.byIcon(Icons.pause), findsOneWidget);
    });

    testWidgets('slideshow auto-advances after 3 seconds', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('photo1'));
      db.photoMeta.upsert(testPhotoMeta('photo2'));
      await pumpPage(tester, 'photo1');

      // Start slideshow
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pumpAndSettle();

      // Advance time by 3 seconds
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Page should have advanced (photo2 should be showing)
      // We can verify by checking the title changed
      expect(find.text('photo2.jpg'), findsOneWidget);
    });

    testWidgets('tapping screen during slideshow pauses it', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('photo1'));
      db.photoMeta.upsert(testPhotoMeta('photo2'));
      await pumpPage(tester, 'photo1');

      // Start slideshow
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pumpAndSettle();

      // Verify pause button is showing
      expect(find.byIcon(Icons.pause), findsOneWidget);

      // Tap the pause button directly (simulates user interaction to stop)
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pumpAndSettle();

      // Should show play button again (paused)
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    });
  });

  // S12（2026-11-26）：长图打开即宽度铺满、顶对齐；普通照片不变。
  group('S12 长图详情打开方式', () {
    /// 原图 Image 的屏幕矩形（PhotoView 的 Transform 已计入）：宽=childW×scale。
    Rect originRect(WidgetTester tester) => tester.getRect(find.byWidgetPredicate(
        (w) => w is Image && w.image is ResizeImage));

    testWidgets('长图（100×2000）打开即宽度铺满、从顶部开始', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('tall').copyWith(width: 100, height: 2000));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
        ],
        child: MaterialApp(
          home: PhotoDetailPage(
            photoId: 'tall',
            context: const PhotoDetailContext(ids: ['tall']),
            originBytesLoader: () async => tinyPng,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final rect = originRect(tester);
      expect(rect.width, closeTo(800, 1), reason: '宽度铺满视口（scale=800/100）');
      expect(rect.top, closeTo(0, 1), reason: '从视口顶部开始');
    });

    testWidgets('横向照片（1600×600）仍整幅 contained 居中显示', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('wide').copyWith(width: 1600, height: 600));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
        ],
        child: MaterialApp(
          home: PhotoDetailPage(photoId: 'wide', originBytesLoader: () async => tinyPng),
        ),
      ));
      await tester.pumpAndSettle();

      // 横向照片高宽比 0.375 < 视口 0.75：不算长图，沿用 contained（0.5）。
      final rect = originRect(tester);
      expect(rect.width, closeTo(800, 1), reason: 'contained：min(800/1600, 600/600)=0.5');
      expect(rect.height, closeTo(300, 1));
      expect(rect.top, closeTo(150, 1), reason: '垂直居中');
    });

    testWidgets('长图翻到中间后下甩不关页（到顶才关）', (tester) async {
      db.photoMeta.upsert(testPhotoMeta('tall').copyWith(width: 100, height: 2000));
      final router = GoRouter(
        initialLocation: '/home',
        routes: [
          GoRoute(
            path: '/home',
            builder: (_, _) => Scaffold(
              body: Center(
                child: Builder(
                  builder: (context) => FilledButton(
                    onPressed: () => context.push('/photo/tall'),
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
      addTearDown(router.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
          libraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
        ],
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开照片'));
      await tester.pumpAndSettle();
      expect(find.byType(PhotoDetailPage), findsOneWidget);

      // 往上拖：长图随之上移（宽度铺满后可平移）。
      await tester.drag(find.byType(PhotoDetailPage), const Offset(0, -300));
      await tester.pumpAndSettle();
      await tester.fling(find.byType(PhotoDetailPage), const Offset(0, 300), 2000);
      await tester.pumpAndSettle();

      expect(find.byType(PhotoDetailPage), findsOneWidget,
          reason: '不在顶边：下甩是往上翻看，不关页');
    });
  });
}
