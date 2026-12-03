/// 分类页「人物」横滑栏 widget 测试（2026-10-18，batch 2 Task 1）。
/// 复用 classify_page_test.dart 的 provider-override 模式：真实 AppDatabase
/// 落 temp 文件，override appDatabaseProvider。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/classify_page.dart';

void main() {
  late File dbFile;
  late AppDatabase db;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('classify_person_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [appDatabaseProvider.overrideWith((ref) async => db)],
      child: const MaterialApp(home: ClassifyPage()),
    ));
    await tester.pumpAndSettle();
  }

  void insertPhoto(String pid) {
    db.photoMeta.upsert(PhotoMeta(
      id: pid,
      path: '/$pid.jpg',
      sha256: 's-$pid',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 16),
    ));
  }

  void insertPersonWithFace({
    required String personId,
    required String name,
    required String photoId,
    required String faceId,
  }) {
    db.faceDao.insertPerson(PersonRow(
      id: personId,
      name: name,
      centroid: Float32List.fromList(List.filled(8, 0.1)),
      size: 2,
      coverFaceId: faceId,
    ));
    db.faceDao.insertFaces([
      FaceRow(
        id: faceId,
        photoId: photoId,
        personId: personId,
        vec: Float32List.fromList(List.filled(8, 0.2)),
        score: 0.9,
        bbox: [0, 0, 100, 100],
        alignedPath: null,
      ),
    ], photoId: photoId);
    // 展示层过滤=livePersons+size>=2（单例不入栏），补第二张照片
    final photoId2 = '${photoId}_2';
    insertPhoto(photoId2);
    db.faceDao.insertFaces([
      FaceRow(
        id: '${faceId}_2',
        photoId: photoId2,
        personId: personId,
        vec: Float32List.fromList(List.filled(8, 0.2)),
        score: 0.9,
        bbox: [0, 0, 100, 100],
        alignedPath: null,
      ),
    ], photoId: photoId2);
  }

  group('人物区块', () {
    testWidgets('命名头像渲染 + 点击开成员弹层', (tester) async {
      insertPhoto('pA');
      insertPersonWithFace(
        personId: 'p0001',
        name: '妈妈',
        photoId: 'pA',
        faceId: 'pA#0',
      );

      await pumpPage(tester);

      expect(find.text('人物'), findsOneWidget);
      expect(find.text('妈妈'), findsOneWidget);

      await tester.tap(find.text('妈妈'));
      await tester.pumpAndSettle();

      // 成员弹层标题=人物名
      expect(find.text('妈妈'), findsWidgets);
    });

    testWidgets('无人物时区块不渲染', (tester) async {
      await pumpPage(tester);
      expect(find.text('人物'), findsNothing);
    });

    testWidgets('长按弹重命名对话框，提交后名字更新', (tester) async {
      insertPhoto('pB');
      insertPersonWithFace(
        personId: 'p0002',
        name: '爸爸',
        photoId: 'pB',
        faceId: 'pB#0',
      );

      await pumpPage(tester);

      await tester.longPress(find.text('爸爸'));
      await tester.pumpAndSettle();

      expect(find.text('重命名人物'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '爷爷');
      await tester.tap(find.widgetWithText(FilledButton, '确定'));
      await tester.pumpAndSettle();

      // DB 已更新
      final persons = db.faceDao.listPersons();
      expect(persons.first.name, equals('爷爷'));
      // UI 已刷新
      expect(find.text('爷爷'), findsOneWidget);
      expect(find.text('爸爸'), findsNothing);
    });

    testWidgets('空名称提交被拒绝', (tester) async {
      insertPhoto('pC');
      insertPersonWithFace(
        personId: 'p0003',
        name: '姐姐',
        photoId: 'pC',
        faceId: 'pC#0',
      );

      await pumpPage(tester);

      await tester.longPress(find.text('姐姐'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '');
      await tester.tap(find.widgetWithText(FilledButton, '确定'));
      await tester.pumpAndSettle();

      // DB 未更新
      final persons = db.faceDao.listPersons();
      expect(persons.first.name, equals('姐姐'));
    });
  });
}
