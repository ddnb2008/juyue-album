// test/ui/pages/people_page_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/people_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('people_page_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  FaceRow makeFace(String id, String photoId, String personId) => FaceRow(
        id: id,
        photoId: photoId,
        personId: personId,
        vec: Float32List(512),
        score: 0.9,
        bbox: [0, 0, 100, 100],
        eyeRatio: 0.30, // ≥0.22 正脸
      );

  testWidgets('命名人物排在未命名前面', (tester) async {
    // 插入 3 人：未命名大(10张)、命名小(2张)、未命名中(5张)
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(testPhotoMeta('big$i'));
    }
    db.photoMeta.upsert(testPhotoMeta('namedA'));
    db.photoMeta.upsert(testPhotoMeta('namedB'));
    for (var i = 0; i < 5; i++) {
      db.photoMeta.upsert(testPhotoMeta('mid$i'));
    }

    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', centroid: Float32List(512), size: 10));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: '小明', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0003', centroid: Float32List(512), size: 5));

    for (var i = 0; i < 10; i++) {
      db.faceDao.insertFaces(
          [makeFace('f_big$i', 'big$i', 'p0001')], photoId: 'big$i');
    }
    db.faceDao.insertFaces(
        [makeFace('f_nA', 'namedA', 'p0002')], photoId: 'namedA');
    db.faceDao.insertFaces(
        [makeFace('f_nB', 'namedB', 'p0002')], photoId: 'namedB');
    for (var i = 0; i < 5; i++) {
      db.faceDao.insertFaces(
          [makeFace('f_mid$i', 'mid$i', 'p0003')], photoId: 'mid$i');
    }

    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();

    // 找到所有 Text widget 的名字标签
    final texts = find
        .byType(Text)
        .evaluate()
        .map((e) => (e.widget as Text).data)
        .toList();
    int nameIdx(String s) => texts.indexWhere((t) => t == s);
    // 命名「小明」应排在未命名（称呼「人物1」/「人物3」）之前
    expect(nameIdx('小明'), lessThan(nameIdx('人物1')));
    expect(nameIdx('人物1'), lessThan(nameIdx('人物3'))); // 未命名内部仍按规模降序
  });

  testWidgets('空 DB → 空页面无崩溃', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();
    // 不崩溃即过
    expect(find.byType(PeoplePage), findsOneWidget);
  });

  testWidgets('展示层过滤：单例人物（size=1）不出现在 allPeopleProvider', (tester) async {
    // person A: 2 live photos + frontal face → should appear
    // person B: 1 live photo + frontal face → should NOT appear (singleton)
    db.photoMeta.upsert(testPhotoMeta('photoA1'));
    db.photoMeta.upsert(testPhotoMeta('photoA2'));
    db.photoMeta.upsert(testPhotoMeta('photoB1'));

    db.faceDao.insertPerson(PersonRow(
        id: 'pA', name: '双照人', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'pB', name: '单照人', centroid: Float32List(512), size: 1));

    db.faceDao.insertFaces(
        [makeFace('fA1', 'photoA1', 'pA')], photoId: 'photoA1');
    db.faceDao.insertFaces(
        [makeFace('fA2', 'photoA2', 'pA')], photoId: 'photoA2');
    db.faceDao.insertFaces(
        [makeFace('fB1', 'photoB1', 'pB')], photoId: 'photoB1');

    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();

    // pA (2 photos) should appear; pB (1 photo) should NOT
    expect(find.text('双照人'), findsOneWidget);
    expect(find.text('单照人'), findsNothing);
  });

  testWidgets('__unassigned__ sentinel 不出现在页面', (tester) async {
    // 插入正常人物（2 张，过 size>=2 展示过滤）+ __unassigned__ sentinel
    db.photoMeta.upsert(testPhotoMeta('photo1'));
    db.photoMeta.upsert(testPhotoMeta('photo2'));
    db.photoMeta.upsert(testPhotoMeta('photo3'));
    db.photoMeta.upsert(testPhotoMeta('photo4'));
    db.photoMeta.upsert(testPhotoMeta('photo5'));
    db.photoMeta.upsert(testPhotoMeta('photo6'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: '妈妈', centroid: Float32List(512), size: 2));
    // K2：sentinel 给足 2 张——只靠 __unassigned__ 过滤才挡得住它；另放一位
    // 未命名的 p 编号人物，证明别名「人物N」照常上屏。
    db.faceDao.insertPerson(PersonRow(
        id: '__unassigned__', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', centroid: Float32List(512), size: 2));
    db.faceDao
        .insertFaces([makeFace('f1', 'photo1', 'p0001')], photoId: 'photo1');
    db.faceDao
        .insertFaces([makeFace('f1b', 'photo2', 'p0001')], photoId: 'photo2');
    db.faceDao.insertFaces([makeFace('f2', 'photo3', '__unassigned__')],
        photoId: 'photo3');
    db.faceDao.insertFaces([makeFace('f2b', 'photo4', '__unassigned__')],
        photoId: 'photo4');
    db.faceDao
        .insertFaces([makeFace('f3', 'photo5', 'p0002')], photoId: 'photo5');
    db.faceDao
        .insertFaces([makeFace('f4', 'photo6', 'p0002')], photoId: 'photo6');

    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();

    // 页面显示「妈妈」与未命名的「人物2」（各 2 张，过展示过滤）。
    expect(find.text('妈妈'), findsOneWidget);
    expect(find.text('人物2'), findsOneWidget,
        reason: 'K2：未命名的 p 编号人物显示称呼「人物N」');
    // __unassigned__ 被过滤：它的回落称呼是「未命名」（非 p 编号 id），不得上屏。
    expect(find.text('未命名'), findsNothing);
    expect(find.text('__unassigned__'), findsNothing);
  });

  testWidgets('窄屏(411dp)不溢出——3列+mainAxisExtent根治', (tester) async {
    // 真机物理尺寸 411x891 @ 2.625 DPR → 逻辑 411x891
    tester.view.physicalSize = const Size(411, 891);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    // 插入 2 人（过 size>=2 过滤）
    db.photoMeta.upsert(testPhotoMeta('n1'));
    db.photoMeta.upsert(testPhotoMeta('n2'));
    db.photoMeta.upsert(testPhotoMeta('n3'));
    db.faceDao.insertPerson(PersonRow(
        id: 'pN1', name: '窄屏甲', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'pN2', centroid: Float32List(512), size: 3));
    db.faceDao.insertFaces([makeFace('fn1', 'n1', 'pN1')], photoId: 'n1');
    db.faceDao.insertFaces([makeFace('fn2', 'n2', 'pN1')], photoId: 'n2');
    db.faceDao.insertFaces([makeFace('fn3', 'n3', 'pN2')], photoId: 'n3');

    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();

    // 旧布局(4列+aspectRatio1.0)在此宽度下每 tile 溢出 2.8px → RenderFlex overflow
    // 新布局(3列+mainAxisExtent:128)必须零异常
    expect(tester.takeException(), isNull);
  });

  testWidgets('每格显示张数+人名', (tester) async {
    // 需要每人至少 2 张存活照片（displayPersons 过滤条件）
    db.photoMeta.upsert(testPhotoMeta('c1'));
    db.photoMeta.upsert(testPhotoMeta('c2'));
    db.photoMeta.upsert(testPhotoMeta('c3'));
    db.photoMeta.upsert(testPhotoMeta('c4'));
    db.faceDao.insertPerson(PersonRow(
        id: 'pC1', name: '测试人', centroid: Float32List(512), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'pC2', centroid: Float32List(512), size: 2));
    db.faceDao.insertFaces([makeFace('fc1', 'c1', 'pC1')], photoId: 'c1');
    db.faceDao.insertFaces([makeFace('fc2', 'c2', 'pC1')], photoId: 'c2');
    db.faceDao.insertFaces([makeFace('fc3', 'c3', 'pC2')], photoId: 'c3');
    db.faceDao.insertFaces([makeFace('fc4', 'c4', 'pC2')], photoId: 'c4');

    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();

    // 命名人物：显示名字 + 「2 张」
    expect(find.text('测试人'), findsOneWidget);
    // 未命名人物：显示「未命名」
    expect(find.text('未命名'), findsOneWidget);
    // 两人都显示「2 张」
    expect(find.text('2 张'), findsNWidgets(2));
  });

  testWidgets('空态文案=暂无多次出现的人物', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: PeoplePage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('暂无多次出现的人物'), findsOneWidget);
  });
}
