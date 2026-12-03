/// 分类页第三版页面冒烟（2026-09-29）：分组渲染 + 卡点按弹成员 Sheet。
/// classifySectionsProvider 以合成 fixture override（no-hardcoding）。
/// 2026-10-13 Task 9 补测：长按重命名流程覆盖。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/classify_data.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;
import 'package:juyue_album/features/classify/cluster_controller.dart'
    show ClusterController, ClusterState, clusterControllerProvider;
import 'package:juyue_album/features/local_mode/active_mode.dart'
    show ActiveMode;
import 'package:juyue_album/features/pipeline/pipeline_controller.dart'
    show ManualRetryOutcome, PipelineController, PipelineState,
        pipelineControllerProvider;
import 'package:juyue_album/ui/pages/classify_page.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

import '../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  Future<void> pumpPage(WidgetTester tester,
      {List<Override> overrides = const []}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        if (overrides.isEmpty)
          appDatabaseProvider.overrideWith((ref) async => db)
        else
          ...overrides,
      ],
      child: const MaterialApp(home: ClassifyPage()),
    ));
    await tester.pumpAndSettle();
  }

  /// ：98/:684 两份 setupClusterData 与 T4 变体（:937）的收敛点。
  /// name!=null 即 named=1+setName（原调用只有 (null,0)/(名,1) 两形态）；
  /// withVectors=true 承接 T4 的零向量 1152。
  void seedCluster(
    AppDatabase db, {
    required String id,
    String? name,
    int members = 3,
    bool withVectors = false,
  }) {
    for (var i = 1; i <= members; i++) {
      final pid = 'p$i';
      db.photoMeta.upsert(PhotoMeta(
        id: pid,
        path: '/$pid.jpg',
        sha256: 's-$pid',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      if (withVectors) {
        db.visualVec.upsert(pid, Float32List(1152));
      }
    }

    db.clusterDao.replaceAll([
      (
        ClusterRow(clusterId: id, size: members, named: name != null ? 1 : 0),
        Float32List(1152),
        [for (var i = 1; i <= members; i++) ('p$i', 0.1 * i)],
      ),
    ]);

    if (name != null) {
      db.clusterDao.setName(id, name, nameSrc: 'auto');
    }
  }

  List<ClassifySection> fixture() => [
        ClassifySection(title: '生活', entries: [
          ClassifyEntry(
            clusterId: 'c0001',
            label: '海边风光',
            count: 3,
            memberIds: const ['p1', 'p2', 'p3'],
            thumbs: const [(path: 'x', pid: 'p1', count: 1)],
          ),
        ]),
        ClassifySection(title: '资料', entries: [
          ClassifyEntry(
            clusterId: 'd0001',
            label: '招生计划',
            count: 4,
            memberIds: const ['p4', 'p5', 'p6', 'p7'],
            thumbs: const [(path: 'x', pid: 'p4', count: 1)],
          ),
        ]),
      ];

  group('基础渲染与交互', () {
    testWidgets('三节标题与卡片渲染（空域隐藏由纯函数保证，此处两节）', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => fixture()),
      ]);
      expect(find.text('分类'), findsOneWidget);
      expect(find.text('生活'), findsOneWidget);
      expect(find.text('资料'), findsOneWidget);
      expect(find.text('海边风光'), findsOneWidget);
      expect(find.text('3 张'), findsOneWidget);
    });

    testWidgets('点卡弹成员 Sheet（标题=簇名）', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => fixture()),
      ]);
      await tester.tap(find.text('海边风光'));
      await tester.pumpAndSettle();
      // Sheet 标题（titleLarge）与卡上标题同名——断言出现 2 处。
      expect(find.text('海边风光'), findsNWidgets(2));
    });
  });

  group('L2 分类未完成状态条', () {
    final retryTaps = <int>[0];
    Future<void> pumpErrorPage(WidgetTester tester,
        {required ActiveMode mode, required bool retry}) async {
      // 档位直接注入 SharedPreferences：验证 active_mode 真源链路，不再 override provider。
      SharedPreferences.setMockInitialValues({'active_mode': mode.name});
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
          classifySectionsProvider.overrideWith((ref) async => fixture()),
          pipelineControllerProvider.overrideWith(() => _RetryPipeline(retryTaps)),
          clusterControllerProvider.overrideWith(() => _ErrorCluster(retry)),
        ],
        child: const MaterialApp(home: ClassifyPage()),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('云端档显示错误文案与重试钮，点击后状态条立即消失', (tester) async {
      retryTaps[0] = 0;
      await pumpErrorPage(tester, mode: ActiveMode.cloud, retry: true);
      expect(find.textContaining('分类未完成'), findsOneWidget);
      expect(find.bySemanticsLabel('重试整理'), findsOneWidget);
      await tester.tap(find.text('重试整理'));
      await tester.pump();
      expect(find.textContaining('分类未完成'), findsNothing);
      expect(retryTaps[0], 1, reason: '点击必须真实请求手动重试');
    });

    testWidgets('本地档显示本地文案且不提供重试钮', (tester) async {
      retryTaps[0] = 0;
      await pumpErrorPage(tester, mode: ActiveMode.local, retry: false);
      expect(find.textContaining('照片较多，本机暂时整理不了'), findsOneWidget);
      expect(find.text('重试整理'), findsNothing);
    });
  });

  group('Task 9: 簇卡片长按重命名已移除', () {
    testWidgets('长按簇卡无反应：不弹 BottomSheet、无「重命名」选项', (tester) async {
      seedCluster(db, id: 'c001');
      await pumpPage(tester);

      // 长按簇卡片
      await tester.longPress(find.text('其他'));
      await tester.pumpAndSettle();

      // 验证无 BottomSheet、无「重命名」选项
      expect(find.text('重命名'), findsNothing);
      expect(find.byIcon(Icons.edit_outlined), findsNothing);
    });

    testWidgets('长按簇卡无「重命名分组」对话框', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 长按簇卡
      await tester.longPress(find.text('海边风光'));
      await tester.pumpAndSettle();

      // 验证无对话框
      expect(find.text('重命名分组'), findsNothing);
    });

    testWidgets('簇卡无「长按重命名」提示角标', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 验证无 drive_file_rename_outline 图标
      expect(find.byIcon(Icons.drive_file_rename_outline), findsNothing);
    });

    testWidgets('人物卡长按仍弹重命名对话框（保护不误删）', (tester) async {
      // Seed: 1 person with 2 faces
      db.photoMeta.upsert(PhotoMeta(
        id: 'pA',
        path: '/pA.jpg',
        sha256: 'shaA',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'pB',
        path: '/pB.jpg',
        sha256: 'shaB',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.faceDao.insertPerson(PersonRow(
        id: 'p0001',
        name: '妈妈',
        centroid: Float32List(512),
        size: 2,
      ));
      db.faceDao.insertFaces([
        FaceRow(
          id: 'fA0',
          photoId: 'pA',
          personId: 'p0001',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
        FaceRow(
          id: 'fB0',
          photoId: 'pB',
          personId: 'p0001',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
      ], photoId: 'pA');

      await pumpPage(tester);

      // 长按人物卡
      await tester.longPress(find.text('妈妈'));
      await tester.pumpAndSettle();

      // 验证重命名对话框出现
      expect(find.text('重命名人物'), findsOneWidget);
    });

    testWidgets('已改名簇不受影响：只收入口不改数据', (tester) async {
      // 插入已改名的簇
      seedCluster(db, id: 'c001', name: '用户自定义名');
      await pumpPage(tester);

      // 验证簇名正常显示
      expect(find.text('用户自定义名'), findsOneWidget);

      // 长按无反应
      await tester.longPress(find.text('用户自定义名'));
      await tester.pumpAndSettle();

      // 验证无重命名入口
      expect(find.text('重命名'), findsNothing);

      // 验证 DB 数据未变
      final clusters = db.clusterDao.listAll();
      final cluster = clusters.firstWhere((c) => c.clusterId == 'c001');
      expect(cluster.name, equals('用户自定义名'));
    });
  });

  group('Task 8: peopleProvider 过滤 __unassigned__', () {
    testWidgets('peopleProvider 不展示 __unassigned__ sentinel', (tester) async {
      // Seed: 2 real people + __unassigned__
      db.photoMeta.upsert(PhotoMeta(
        id: 'pA',
        path: '/pA.jpg',
        sha256: 'shaA',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'pB',
        path: '/pB.jpg',
        sha256: 'shaB',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'pB2',
        path: '/pB2.jpg',
        sha256: 'shaB2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.faceDao.insertPerson(PersonRow(
        id: 'p0001',
        name: '妈妈',
        centroid: Float32List(512),
        size: 1,
      ));
      db.faceDao.insertFaces([
        FaceRow(
          id: 'fA0',
          photoId: 'pA',
          personId: 'p0001',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
      ], photoId: 'pA');

      db.faceDao.insertPerson(PersonRow(
        id: 'p0002',
        centroid: Float32List(512),
        size: 2,
      ));
      db.faceDao.insertFaces([
        FaceRow(
          id: 'fB0',
          photoId: 'pB',
          personId: 'p0002',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
      ], photoId: 'pB');
      db.faceDao.insertFaces([
        FaceRow(
          id: 'fB1',
          photoId: 'pB2',
          personId: 'p0002',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
      ], photoId: 'pB2');

      // Create __unassigned__ with a face
      db.faceDao.insertPerson(PersonRow(
        id: '__unassigned__',
        centroid: Float32List(512),
        size: 0,
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'pX',
        path: '/pX.jpg',
        sha256: 'shaX',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.faceDao.insertFaces([
        FaceRow(
          id: 'fX0',
          photoId: 'pX',
          personId: '__unassigned__',
          vec: Float32List(512),
          score: 0.9,
          bbox: [0, 0, 100, 100],
        ),
      ], photoId: 'pX');
      db.faceDao.updatePerson('__unassigned__', size: 1);

      await pumpPage(tester);

      // Verify: __unassigned__ not in people list
      // K2：未命名的 p0002 显示称呼「人物2」；被过滤的 __unassigned__ 若漏出来
      // 会显示「未命名」（非 p 编号 id 的回落称呼）——两处都断才保住过滤的牙。
      expect(find.text('人物2'), findsWidgets);
      expect(find.text('未命名'), findsNothing);
      expect(find.text('__unassigned__'), findsNothing);
    });

    testWidgets('K2：人物栏里未命名的 p 编号人物显示「人物N」，不出「未命名」也不出编号', (tester) async {
      for (final id in ['q1', 'q2']) {
        db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
      }
      db.faceDao.insertPerson(PersonRow(
          id: 'p0042', centroid: Float32List(512), size: 2));
      for (final id in ['q1', 'q2']) {
        db.faceDao.insertFaces([
          FaceRow(
            id: 'f-$id',
            photoId: id,
            personId: 'p0042',
            vec: Float32List(512),
            score: 0.9,
            bbox: [0, 0, 100, 100],
          ),
        ], photoId: id);
      }

      await pumpPage(tester);

      // 整数部分作称呼（p0042 → 人物42），与助手回执同一称呼。
      expect(find.text('人物42'), findsOneWidget);
      expect(find.text('未命名'), findsNothing);
      expect(find.text('p0042'), findsNothing);
    });
  });

  group('Task 2: 其他节折叠交互+簇→分组正名', () {
    List<ClassifySection> fixtureWithOther() => [
          ClassifySection(title: '生活', entries: [
            ClassifyEntry(
              clusterId: 'c0001',
              label: '海边风光',
              count: 3,
              memberIds: const ['p1', 'p2', 'p3'],
              thumbs: const [(path: 'x', pid: 'p1', count: 1)],
            ),
          ]),
          ClassifySection(
            title: '其他 5 组',
            isOther: true,
            entries: [
              ClassifyEntry(
                clusterId: 'd0099',
                label: '小分组A',
                count: 2,
                memberIds: const ['p90', 'p91'],
                thumbs: const [(path: 'x', pid: 'p90', count: 1)],
              ),
              ClassifyEntry(
                clusterId: 'd0100',
                label: '小分组B',
                count: 2,
                memberIds: const ['p92', 'p93'],
                thumbs: const [(path: 'x', pid: 'p92', count: 1)],
              ),
            ],
          ),
        ];

    testWidgets('其他节默认折叠：节头可见，卡片不可见', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => fixtureWithOther()),
      ]);

      // 节头可见
      expect(find.text('其他 5 组'), findsOneWidget);
      // 卡片不可见（折叠状态）
      expect(find.text('小分组A'), findsNothing);
      expect(find.text('小分组B'), findsNothing);
    });

    testWidgets('点节头展开：卡片出现', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => fixtureWithOther()),
      ]);

      // 点击节头展开
      await tester.tap(find.text('其他 5 组'));
      await tester.pumpAndSettle();

      // 卡片现在可见
      expect(find.text('小分组A'), findsOneWidget);
      expect(find.text('小分组B'), findsOneWidget);
    });

    testWidgets('再点节头收起：卡片消失', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => fixtureWithOther()),
      ]);

      // 展开
      await tester.tap(find.text('其他 5 组'));
      await tester.pumpAndSettle();
      expect(find.text('小分组A'), findsOneWidget);

      // 收起
      await tester.tap(find.text('其他 5 组'));
      await tester.pumpAndSettle();

      // 卡片消失
      expect(find.text('小分组A'), findsNothing);
      expect(find.text('小分组B'), findsNothing);
    });

    testWidgets('空库文案：「暂无分组」', (tester) async {
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => []),
      ]);

      expect(find.text('暂无分组——扫描入库后管线自动聚类'), findsOneWidget);
    });
  });

  group('Task 5: 收藏伪相册入口', () {
    testWidgets('收藏卡渲染：标题「我的收藏」+ 计数 + 红心图标', (tester) async {
      // Seed: 3 张照片，2 张收藏
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 'sha1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
        isFavorite: true,
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 'sha2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
        isFavorite: true,
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p3',
        path: '/p3.jpg',
        sha256: 'sha3',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
        isFavorite: false,
      ));

      await pumpPage(tester);

      // 验证收藏卡标题、计数、图标
      expect(find.text('我的收藏'), findsOneWidget);
      expect(find.text('2 张'), findsOneWidget);
      expect(find.byIcon(Icons.favorite), findsOneWidget);
    });

    testWidgets('点收藏卡打开 member sheet', (tester) async {
      // Seed: 2 张收藏
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 'sha1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
        isFavorite: true,
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 'sha2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
        isFavorite: true,
      ));

      await pumpPage(tester);

      // 点收藏卡
      await tester.tap(find.text('我的收藏'));
      await tester.pumpAndSettle();

      // 验证 member sheet 打开（标题出现 2 处：卡片 + sheet）
      expect(find.text('我的收藏'), findsNWidgets(2));
      expect(find.text('2 张'), findsNWidgets(2));
    });

    testWidgets('0 收藏时不渲染收藏卡', (tester) async {
      // 空库
      await pumpPage(tester);

      expect(find.text('我的收藏'), findsNothing, reason: '首行不给空壳入口');
      expect(find.text('0 张'), findsNothing);
      expect(find.byIcon(Icons.favorite), findsNothing);
    });

    testWidgets('库里有 2 张收藏后收藏卡出现并显示「2 张」', (tester) async {
      // 空库起手：卡不出现。
      await pumpPage(tester);
      expect(find.text('我的收藏'), findsNothing);

      for (var i = 1; i <= 2; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 10, 25),
          isFavorite: true,
        ));
      }
      // 与扫描入库同一条刷新链：库版本 bump（ingest 同款调用）→ 收藏计数重读。
      final container =
          ProviderScope.containerOf(tester.element(find.byType(ClassifyPage)));
      container.read(libraryVersionProvider.notifier).bump();
      await tester.pumpAndSettle();

      expect(find.text('我的收藏'), findsOneWidget);
      expect(find.text('2 张'), findsOneWidget);
      expect(find.byIcon(Icons.favorite), findsOneWidget);
    });
  });

  group('Task 2: 簇卡窄屏竖排修复', () {
    testWidgets('360dp 窄屏：计数 pill 单行横排（高度 <40）', (tester) async {
      // 设置 360dp 逻辑宽（dpr=3）
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 构造大计数 + 4 缩略图的簇卡 fixture
      await pumpPage(tester, overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        classifySectionsProvider.overrideWith((ref) async => [
              ClassifySection(title: '生活', entries: [
                ClassifyEntry(
                  clusterId: 'c9999',
                  label: '超长簇名测试用',
                  count: 655,
                  memberIds: const ['p1', 'p2', 'p3', 'p4'],
                  thumbs: const [
                    (path: 'x', pid: 'p1', count: 1),
                    (path: 'x', pid: 'p2', count: 1),
                    (path: 'x', pid: 'p3', count: 1),
                    (path: 'x', pid: 'p4', count: 1),
                  ],
                ),
              ]),
            ]),
      ]);

      // 找到 "655 张" pill
      final pillFinder = find.text('655 张');
      expect(pillFinder, findsOneWidget);

      // 获取 pill 的 RenderBox，断言高度 <40（单行）
      final pillBox = tester.renderObject(pillFinder) as RenderBox;
      expect(pillBox.size.height, lessThan(40),
          reason: 'pill 高度应 <40 逻辑像素（单行），实际=${pillBox.size.height}');
    });
  });

  group('Task T1: 簇卡 ⋯ 操作菜单', () {
    testWidgets('簇卡右上角有 ⋯ 菜单按钮', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 验证 ⋯ 按钮存在
      expect(find.byIcon(Icons.more_vert), findsOneWidget);
    });

    testWidgets('点 ⋯ 按钮弹出操作表，含「重命名」和「查看成员」两项', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 点 ⋯ 按钮
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 验证操作表有两项
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('查看成员'), findsOneWidget);
      expect(find.byIcon(Icons.edit), findsOneWidget);
      expect(find.byIcon(Icons.grid_view), findsOneWidget);
    });

    testWidgets('通过菜单重命名簇，卡片显示新名称', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 点 ⋯ 按钮
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 点「重命名」
      await tester.tap(find.text('重命名'));
      await tester.pumpAndSettle();

      // 验证对话框出现
      expect(find.text('重命名分组'), findsOneWidget);

      // 输入新名称
      await tester.enterText(find.byType(TextField), '新的簇名');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      // 验证卡片显示新名称
      expect(find.text('新的簇名'), findsOneWidget);
      expect(find.text('海边风光'), findsNothing);

      // 验证 DB 已更新
      final cluster = db.clusterDao.listAll().first;
      expect(cluster.name, equals('新的簇名'));
    });

    testWidgets('通过菜单打开成员 Sheet', (tester) async {
      seedCluster(db, id: 'c001', name: '海边风光');
      await pumpPage(tester);

      // 点 ⋯ 按钮
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 点「查看成员」
      await tester.tap(find.text('查看成员'));
      await tester.pumpAndSettle();

      // 验证成员 Sheet 打开（标题出现 2 处：卡片 + sheet）
      expect(find.text('海边风光'), findsNWidgets(2));
      expect(find.text('3 张'), findsNWidgets(2));
    });
  });

  group('Task T2: 成员照片长按移出本组', () {
    void setupClusterWithVectors(String clusterId, int photoCount) {
      // 插入照片元数据 + 向量
      for (var i = 1; i <= photoCount; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));

        // 插入视觉向量（必须，否则无法创建新簇）
        final vec = Float32List(1152);
        for (var j = 0; j < 1152; j++) {
          vec[j] = (i * j * 0.001);
        }
        db.visualVec.upsert(pid, vec);
      }

      // 插入簇数据
      final members = <(String, double)>[];
      for (var i = 1; i <= photoCount; i++) {
        members.add(('p$i', 0.1 * i));
      }

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: clusterId, size: photoCount, named: 1),
          Float32List(1152),
          members,
        ),
      ]);

      db.clusterDao.setName(clusterId, '测试簇', nameSrc: 'auto');
    }

    testWidgets('成员弹层长按照片弹出菜单含「移出本组」', (tester) async {
      setupClusterWithVectors('c001', 3);
      await pumpPage(tester);

      // 打开成员 Sheet
      await tester.tap(find.text('测试簇'));
      await tester.pumpAndSettle();

      // 长按成员 Sheet 中的照片（PhotoImage 所在的 InkWell）
      final photoImage = find.byType(PhotoImage).first;
      expect(photoImage, findsOneWidget, reason: '应该至少有一张照片');

      // 找到包含 PhotoImage 的 InkWell（照片瓦片）
      final photoTile = find.ancestor(of: photoImage, matching: find.byType(InkWell)).first;

      await tester.longPress(photoTile, warnIfMissed: false);
      await tester.pumpAndSettle();

      // 验证菜单弹出
      expect(find.text('移出本组'), findsOneWidget);
      expect(find.byIcon(Icons.remove_circle_outline), findsOneWidget);
    });

    testWidgets('点击「移出本组」后照片从成员列表消失', (tester) async {
      setupClusterWithVectors('c001', 3);
      await pumpPage(tester);

      // 记录初始 photo_cluster 行数
      final initialRowCount = db.db.select(
          'SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;

      // 打开成员 Sheet
      await tester.tap(find.text('测试簇'));
      await tester.pumpAndSettle();

      // 长按成员 Sheet 中的照片
      final photoImage = find.byType(PhotoImage).first;
      final photoTile = find.ancestor(of: photoImage, matching: find.byType(InkWell)).first;

      await tester.longPress(photoTile, warnIfMissed: false);
      await tester.pumpAndSettle();

      // 点击「移出本组」
      await tester.tap(find.text('移出本组'));
      await tester.pumpAndSettle();

      // 验证 Sheet 关闭（成员 Sheet 不再显示）
      expect(find.text('3 张'), findsNothing);

      // 验证 DB：photo_cluster 总行数不变（schema 铁律：改派非删除）
      final finalRowCount = db.db.select(
          'SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;
      expect(finalRowCount, equals(initialRowCount));

      // 验证 DB：原簇 size-1
      final oldCluster = db.clusterDao.listAll().firstWhere(
          (c) => c.clusterId == 'c001');
      expect(oldCluster.size, equals(2));

      // 验证 DB：新单张簇存在
      final allClusters = db.clusterDao.listAll();
      final singletonCluster = allClusters.where(
          (c) => c.size == 1 && c.clusterId.startsWith('move_'));
      expect(singletonCluster.length, equals(1));

      // 验证：该照片在新簇中
      final singletonCid = singletonCluster.first.clusterId;
      final members = db.clusterDao.memberIds(singletonCid);
      expect(members, contains('p1'));
    });
  });

  group('T4: 拆散簇功能', () {
    testWidgets('操作表第三项「解除分组」显示（中性图标）', (tester) async {
      seedCluster(db, id: 'c001', name: '测试分组', members: 3, withVectors: true);
      await pumpPage(tester);

      // 点 ⋯ 钮弹操作表
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 验证「拆散此组」项存在
      expect(find.text('解除分组'), findsOneWidget);

      // 验证红色样式（通过 Theme.of(context).colorScheme.error）
      // widget 测试环境无法直接断言颜色，改用语义：文本+图标同时存在
      expect(find.byIcon(Icons.call_split), findsOneWidget);
    });

    testWidgets('确认对话框文案包含关键信息', (tester) async {
      seedCluster(db, id: 'c001', name: '测试分组', members: 3, withVectors: true);
      await pumpPage(tester);

      // 打开操作表
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 点「解除分组」
      await tester.tap(find.text('解除分组'));
      await tester.pumpAndSettle();

      // 验证对话框标题
      expect(find.descendant(of: find.byType(AlertDialog), matching: find.text('解除分组')), findsOneWidget);

      // 验证关键文案
      expect(find.textContaining('3 张照片'), findsOneWidget);
      expect(find.textContaining('归入「其他」'), findsOneWidget);
      expect(find.textContaining('不会消失'), findsOneWidget);
      expect(find.textContaining('时间线不变'), findsOneWidget);

      // 验证按钮
      expect(find.text('取消'), findsOneWidget);
      expect(find.text('确定解除'), findsOneWidget);
    });

    testWidgets('取消路径：无 DB 变化', (tester) async {
      seedCluster(db, id: 'c001', name: '测试分组', members: 3, withVectors: true);
      await pumpPage(tester);

      final beforeClusterCount = db.clusterDao.count();
      final beforeRows = db.db.select('SELECT COUNT(*) c FROM photo_cluster');
      final beforePcCount = beforeRows.first['c'] as int;

      // 打开操作表
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      // 点「解除分组」
      await tester.tap(find.text('解除分组'));
      await tester.pumpAndSettle();

      // 点「取消」
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 验证 DB 无变化
      final afterClusterCount = db.clusterDao.count();
      final afterRows = db.db.select('SELECT COUNT(*) c FROM photo_cluster');
      final afterPcCount = afterRows.first['c'] as int;

      expect(afterClusterCount, equals(beforeClusterCount));
      expect(afterPcCount, equals(beforePcCount));

      // 原簇仍存在
      final clusters = db.clusterDao.listAll();
      expect(clusters.any((c) => c.clusterId == 'c001'), isTrue);
    });
  });

  group('R2-9: 组长按选择合并', () {
    // 两簇互异成员：c001=甲组(p1-p3)、c002=乙组(p4-p5)——供合并断言。
    void seedTwoClusters() {
      for (var i = 1; i <= 5; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
      }
      List<(String, double)> members(int from, int to) =>
          [for (var i = from; i <= to; i++) ('p$i', 0.1 * i)];
      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 3, named: 1),
          Float32List(1152),
          members(1, 3),
        ),
        (
          ClusterRow(clusterId: 'c002', size: 2, named: 1),
          Float32List(1152),
          members(4, 5),
        ),
      ]);
      db.clusterDao.setName('c001', '甲组', nameSrc: 'auto');
      db.clusterDao.setName('c002', '乙组', nameSrc: 'auto');
    }

    /// 带 container 句柄的 pump（libraryVersion bump 断言需要）。
    late ProviderContainer container;
    Future<void> pumpSelectable(WidgetTester tester) async {
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ClassifyPage()),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> selectTwo(WidgetTester tester) async {
      await tester.longPress(find.text('甲组'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('乙组'));
      await tester.pumpAndSettle();
    }

    testWidgets('长按簇卡进选择态：AppBar 显示「已选 1 组」', (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);

      await tester.longPress(find.text('甲组'));
      await tester.pumpAndSettle();

      expect(find.text('已选 1 组'), findsOneWidget);
      expect(find.text('分类'), findsNothing);
    });

    testWidgets('tap 切换选中：选满 2 组合并钮 enabled，1 组 disabled，退出清空',
        (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);

      await tester.longPress(find.text('甲组'));
      await tester.pumpAndSettle();
      final mergeBtn =
          tester.widget<TextButton>(find.widgetWithText(TextButton, '合并'));
      expect(mergeBtn.onPressed, isNull); // 1 组 <2 → disabled

      await tester.tap(find.text('乙组'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 组'), findsOneWidget);
      expect(
          tester
              .widget<TextButton>(
                  find.widgetWithText(TextButton, '合并'))
              .onPressed,
          isNotNull);

      // 取消乙组 → 回 1 组 disabled
      await tester.tap(find.text('乙组'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 组'), findsOneWidget);
      expect(
          tester
              .widget<TextButton>(
                  find.widgetWithText(TextButton, '合并'))
              .onPressed,
          isNull);

      // 退出选择态：清空且回常规 AppBar
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('分类'), findsOneWidget);
      expect(find.textContaining('已选'), findsNothing);
    });

    testWidgets('确认合并：成员并入保留组（默认=成员多的组）、库版本 bump、选择态退出',
        (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);
      final v0 = container.read(libraryVersionProvider);

      await selectTwo(tester);
      await tester.tap(find.text('合并'));
      await tester.pumpAndSettle();

      // 对话框：不可撤销披露 + 默认保留=成员多的甲组
      expect(find.textContaining('不可撤销'), findsOneWidget);
      final keepChip = tester.widget<ChoiceChip>(
          find.widgetWithText(ChoiceChip, '甲组（3 张）'));
      expect(keepChip.selected, isTrue);
      final dropChip = tester.widget<ChoiceChip>(
          find.widgetWithText(ChoiceChip, '乙组（2 张）'));
      expect(dropChip.selected, isFalse);

      await tester.tap(find.text('确定合并'));
      await tester.pumpAndSettle();

      // DB：全部 5 张挂 c001，c002 簇行删除
      final keepMembers = db.clusterDao.memberIds('c001');
      expect(keepMembers, containsAll(['p1', 'p2', 'p3', 'p4', 'p5']));
      final clusters = db.clusterDao.listAll();
      expect(clusters.any((c) => c.clusterId == 'c002'), isFalse);
      expect(clusters.firstWhere((c) => c.clusterId == 'c001').size, 5);

      // provider invalidated：乙组卡消失
      expect(find.text('乙组'), findsNothing);
      // libraryVersion bumped（相册日行同步）
      expect(container.read(libraryVersionProvider), v0 + 1);
      // 选择态退出 + SnackBar
      expect(find.text('分类'), findsOneWidget);
      expect(find.textContaining('已选'), findsNothing);
      expect(find.text('已合并'), findsOneWidget);
    });

    testWidgets('对话框换选保留名：乙组被保留、甲组并入', (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);

      await selectTwo(tester);
      await tester.tap(find.text('合并'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('乙组（2 张）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定合并'));
      await tester.pumpAndSettle();

      final keepMembers = db.clusterDao.memberIds('c002');
      expect(keepMembers, containsAll(['p1', 'p2', 'p3', 'p4', 'p5']));
      expect(
          db.clusterDao.listAll().any((c) => c.clusterId == 'c001'), isFalse);
    });

    testWidgets('取消路径：零写库', (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);

      await selectTwo(tester);
      await tester.tap(find.text('合并'));
      await tester.pumpAndSettle();

      final beforeClusters = db.clusterDao.count();
      final beforeRows = db.db
          .select('SELECT COUNT(*) c FROM photo_cluster')
          .first['c'] as int;

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(db.clusterDao.count(), beforeClusters);
      expect(
          db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c']
              as int,
          beforeRows);
    });

    testWidgets('存在性复查：确认时目标组已消失→提示刷新零写库', (tester) async {
      seedTwoClusters();
      await pumpSelectable(tester);

      await selectTwo(tester);
      await tester.tap(find.text('合并'));
      await tester.pumpAndSettle();

      // 对话框打开后 drop 组被并发删除（模拟并发场景）
      db.db.execute("DELETE FROM cluster WHERE cluster_id = 'c002'");

      await tester.tap(find.text('确定合并'));
      await tester.pumpAndSettle();

      expect(find.text('分组已变化，请刷新后重试'), findsOneWidget);
      // 零写库：c002 成员关系原样（memberIds 无排序保证，按集合比）
      expect(db.clusterDao.memberIds('c002'), unorderedEquals(['p4', 'p5']));
    });
  });
}

/// 手动重试探针：只记录 tap，不触发真实管线（无平台通道依赖）。
class _RetryPipeline extends PipelineController {
  _RetryPipeline(this.taps);
  final List<int> taps;

  @override
  PipelineState build() => const PipelineState();

  @override
  Future<ManualRetryOutcome> requestManualRetry() async {
    taps[0]++;
    return ManualRetryOutcome.notRun;
  }
}

class _ErrorCluster extends ClusterController {
  _ErrorCluster(this.retry);
  final bool retry;

  @override
  ClusterState build() => ClusterState(
        error: retry
            ? '分类未完成：本机算力不足，云端暂不可用时会再试；持续失败需换小批量或稍后再试'
            : '分类未完成：照片较多，本机暂时整理不了；可以切换到云端处理（照片会压缩后上传，需重新处理整库，建议在 Wi-Fi 下）',
      );
}
