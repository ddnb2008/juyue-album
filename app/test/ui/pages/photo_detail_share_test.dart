// P5：详情页顶栏分享钮——点了走 shareImage；原图解析失败回退缩略图。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';

PhotoMeta testMeta({required String id, String? thumbPath}) => PhotoMeta(
    id: id, path: '/$id.jpg', sha256: 's-$id', dirName: 'Camera',
    fileName: '$id.jpg', modality: MediaModality.photo,
    mediaSource: MediaSource.camera, textDominant: false,
    timeSource: TimeSource.exif, exifTime: DateTime(2026, 7, 15),
    thumbPath: thumbPath);

Future<void> pumpDetailPage(WidgetTester tester, {required PhotoMeta meta}) async {
  final tmpDir = Directory.systemTemp.createTempSync('detail_share_test');
  final dbFile = File('${tmpDir.path}/a.db');
  final db = AppDatabase.openAt(dbFile);
  db.photoMeta.upsert(meta);
  addTearDown(() => db.close());
  addTearDown(() => tmpDir.deleteSync(recursive: true));

  await tester.pumpWidget(ProviderScope(
    overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ],
    child: MaterialApp(
      home: PhotoDetailPage(photoId: meta.id),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('顶栏有分享按钮，点击调用 app/share channel', (tester) async {
    String? sharedPath;
    TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('app/share'), (call) async {
      sharedPath = call.arguments as String?;
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), null));
    await pumpDetailPage(tester, meta: testMeta(id: 'p1', thumbPath: '/thumb/p1.jpg'));

    // Verify share button exists
    expect(find.byTooltip('分享'), findsOneWidget);

    await tester.tap(find.byTooltip('分享'));
    // Run all async operations including timers and microtasks
    await tester.runAsync(() async {
      await Future.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(sharedPath, isNotNull); // 原图解析失败→至少回退 thumbPath 非空调用
  });
}