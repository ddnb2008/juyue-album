/// handtest-r2 R2-3 分类页滑动序 + B 镜补 person.size canonical 补测。
///
/// 覆盖三件（车道新文件）：
/// 1. 生产 router classifyPhotoDetail builder 消费 state.extra——查看器按
///    ids 序滑动（b→c），不再回退相册物理序。
/// 2. MemberGridSheet 点 tile push 携 PhotoDetailContext（ids=sheet 列表、
///    initialIndex=点中位次）——单点覆盖收藏/簇成员/人物三入口。
/// 3. 「移出此人物」后 person.size 写 canonical 口径=facesOfPerson（活照片
///    脸数），与 repairPersons/mergePersons 一致；旧照片数口径是区分器。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/app/router.dart' show router;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show
        appDatabaseProvider,
        ingestControllerProvider,
        IngestController,
        IngestPhase,
        IngestState;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';
import 'package:juyue_album/ui/widgets/member_grid_sheet.dart';
import 'package:juyue_album/ui/widgets/photo_detail_context.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

import '../helpers/db_kit.dart' show testPhotoMeta;

/// 固定 scanning 初始态的 ingest 替身（scanbar_ingest_gate_test 同型）：
/// 压住生产 router 首页相册分支 initState 的 runIfNeeded 自动触发，
/// 测试库零管线跑动、零网络面。
class _StubIngestController extends IngestController {
  _StubIngestController(this.initialState);

  final IngestState initialState;

  @override
  IngestState build() => initialState;
}

void main() {
  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    // 生产 router redirect 需要「已完成引导」种子（widget_test 同款），
    // 否则新装判空库会被重定向进 /onboarding。
    SharedPreferences.setMockInitialValues({'onboarding_done_v1': 'cloud'});
    tmp = Directory.systemTemp.createTempSync('classify_extra_test');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
    // router 是库级单例，push 状态跨用例残留——归位相册（widget_test 同款）。
    router.go('/');
  });

  group('R2-3 router classify branch', () {
    testWidgets('classify/photo 带 extra：查看器按 ids 序滑动（b→c）', (tester) async {
      for (final id in ['a', 'b', 'c']) {
        db.photoMeta
            .upsert(testPhotoMeta(id).copyWith(width: 1080, height: 1920));
      }
      router.go('/');
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
        ingestControllerProvider.overrideWith(
            () => _StubIngestController(const IngestState(phase: IngestPhase.scanning))),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();

      router.push(
        '/classify/photo/b',
        extra: PhotoDetailContext(ids: const ['a', 'b', 'c'], initialIndex: 0),
      );
      await tester.pumpAndSettle();

      expect(find.byType(PhotoDetailPage), findsOneWidget);
      // 初始页=b（ids 序 index 1）：ctx 列表在驱动查看器，顶栏标题=当前照片
      expect(find.text('b.jpg'), findsOneWidget);
      final gallery = tester.widget<PhotoViewGallery>(find.byType(PhotoViewGallery));
      expect(gallery.itemCount, 3);

      // 左滑 → ids 序下一张 c
      await tester.fling(
          find.byType(PhotoViewGallery), const Offset(-300, 0), 2000.0);
      await tester.pumpAndSettle();
      expect(find.text('c.jpg'), findsOneWidget);
    });

    testWidgets('ctx 序与相册序不同源：滑动序跟 ctx 列表非相册物理序（反回退锁）',
        (tester) async {
      // ctx ids=[c,a,b] 与库序 [a,b,c] 刻意不同源：若 builder 丢 extra，
      // 查看器回退相册序，从 c（末页）左滑不动或进 b——均非 a，本测必红。
      for (final id in ['a', 'b', 'c']) {
        db.photoMeta
            .upsert(testPhotoMeta(id).copyWith(width: 1080, height: 1920));
      }
      router.go('/');
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
        ingestControllerProvider.overrideWith(() =>
            _StubIngestController(
                const IngestState(phase: IngestPhase.scanning))),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();

      router.push(
        '/classify/photo/c',
        extra: PhotoDetailContext(ids: const ['c', 'a', 'b'], initialIndex: 0),
      );
      await tester.pumpAndSettle();

      expect(find.text('c.jpg'), findsOneWidget);
      await tester.fling(
          find.byType(PhotoViewGallery), const Offset(-300, 0), 2000.0);
      await tester.pumpAndSettle();
      // ctx 序下一张=a（相册序下 c 是末页/下一张=b，都推不出 a）
      expect(find.text('a.jpg'), findsOneWidget);
    });
  });

  group('R2-3 member sheet push extra', () {
    testWidgets('点 tile push 携 extra：ids=sheet 列表、initialIndex=点中位次',
        (tester) async {
      for (final id in ['p1', 'p2', 'p3']) {
        db.photoMeta.upsert(testPhotoMeta(id));
      }
      final pushed = <PhotoDetailContext?>[];
      final testRouter = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
              body: Center(
                child: Builder(
                  builder: (context) => FilledButton(
                    onPressed: () => showMemberSheet(
                      context,
                      title: '测试组',
                      subtitle: '3 张',
                      photoIds: const ['p1', 'p2', 'p3'],
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/classify/photo/:id',
            builder: (_, s) {
              pushed.add(s.extra as PhotoDetailContext?);
              return Scaffold(
                  body: Center(child: Text('detail:${s.pathParameters['id']}')));
            },
          ),
        ],
      );
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: testRouter),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      final tiles = find.ancestor(
          of: find.byType(PhotoImage), matching: find.byType(InkWell));
      expect(tiles, findsNWidgets(3));

      await tester.tap(tiles.at(1));
      await tester.pumpAndSettle();

      expect(pushed, hasLength(1));
      final ctx = pushed.single;
      expect(ctx, isNotNull);
      expect(ctx!.ids, ['p1', 'p2', 'p3']);
      expect(ctx.initialIndex, 1);
      expect(find.text('detail:p2'), findsOneWidget);
    });
  });

  group('B 镜补 person.size canonical', () {
    testWidgets('移出此人物后 size=facesOfPerson（活照片脸数）非照片数', (tester) async {
      // 区分器夹具：人物 3 脸 = pA 两脸 + pB 一脸。移出 pB 后
      // canonical（facesOfPerson）=2，旧照片数口径（photoIdsOfPerson）=1。
      db.photoMeta.upsert(testPhotoMeta('pA'));
      db.photoMeta.upsert(testPhotoMeta('pB'));
      db.faceDao.insertPerson(PersonRow(
        id: 'p0001',
        name: '妈妈',
        centroid: Float32List(512),
        size: 3,
      ));
      db.faceDao.insertFaces([
        FaceRow(
            id: 'fA0',
            photoId: 'pA',
            personId: 'p0001',
            vec: Float32List(512),
            score: 0.9,
            bbox: [0, 0, 100, 100]),
        FaceRow(
            id: 'fA1',
            photoId: 'pA',
            personId: 'p0001',
            vec: Float32List(512),
            score: 0.8,
            bbox: [0, 0, 100, 100]),
      ], photoId: 'pA');
      db.faceDao.insertFaces([
        FaceRow(
            id: 'fB0',
            photoId: 'pB',
            personId: 'p0001',
            vec: Float32List(512),
            score: 0.7,
            bbox: [0, 0, 100, 100]),
      ], photoId: 'pB');

      final testRouter = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
              body: Center(
                child: Builder(
                  builder: (context) => FilledButton(
                    onPressed: () => showMemberSheet(
                      context,
                      title: '妈妈',
                      subtitle: '2 张照片',
                      photoIds: const ['pA', 'pB'],
                      personId: 'p0001',
                      personName: '妈妈',
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/classify/photo/:id',
            builder: (_, _) => const Scaffold(body: Text('detail')),
          ),
        ],
      );
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: testRouter),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      final tiles = find.ancestor(
          of: find.byType(PhotoImage), matching: find.byType(InkWell));
      await tester.longPress(tiles.at(1), warnIfMissed: false); // pB
      await tester.pumpAndSettle();
      expect(find.text('移出此人物'), findsOneWidget);

      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      // canonical 口径：pB 的脸已移走，pA 上仍活两张脸 → size=2
      expect(db.faceDao.facesOfPerson('p0001').length, 2);
      final size = db.db
          .select('SELECT size FROM person WHERE id = ?', ['p0001'])
          .first['size'] as int;
      expect(size, 2);
      // 区分器：照片数口径=1——旧实现会把 size 写成 1（回归锁）
      expect(db.faceDao.photoIdsOfPerson('p0001').length, 1);
    });
  });
}
