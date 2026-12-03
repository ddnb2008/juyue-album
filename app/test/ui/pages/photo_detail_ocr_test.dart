library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, photoDetailProvider, ocrTextProvider, libraryProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;
  String? clipboardText;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('photo_detail_ocr_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    // Mock clipboard channel to avoid hangs in test environment.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboardText = call.arguments['text'] as String?;
        return null;
      }
      if (call.method == 'Clipboard.getData') {
        return clipboardText == null ? null : {'text': clipboardText};
      }
      return null;
    });
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    clipboardText = null;
  });

  /// Helper to pump PhotoDetailPage with ProviderScope overrides
  /// (matches plan requirement: pumpDetailPage helper + ProviderScope overrides)
  Future<void> pumpDetailPage(
    WidgetTester tester, {
    required List<Override> overrides,
    String photoId = 'p1',
  }) async {
    final p = testPhotoMeta(photoId);
    db.photoMeta.upsert(p);

    await tester.pumpWidget(ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        libraryProvider.overrideWith((ref) async => [p]),
        photoDetailProvider.overrideWith((ref, id) async => p),
        ...overrides,
      ],
      child: MaterialApp(home: PhotoDetailPage(photoId: photoId)),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('信息面板显示 OCR 文本并可复制', (tester) async {
    const row = OcrRow(
        photoId: 'p1',
        text: '发票抬头 ABC 公司',
        density: 0.1,
        nBlocks: 2,
        status: 'done',
        source: 'fc');

    await pumpDetailPage(tester,
        overrides: [ocrTextProvider.overrideWith((ref, id) async => row)]);

    await tester.tap(find.byTooltip('详细信息'));
    await tester.pumpAndSettle(const Duration(seconds: 2));

    // Scroll to bring OCR section into view (off-screen initially in shrinkWrap ListView)
    await tester.fling(find.byType(ListView).last, const Offset(0, -500), 1000);
    await tester.pumpAndSettle();

    // The OCR text should be visible
    expect(find.text('发票抬头 ABC 公司'), findsOneWidget);
    await tester.tap(find.byTooltip('复制 OCR 文本'));
    await tester.pump();
    expect(find.text('已复制'), findsOneWidget);
    expect((await Clipboard.getData('text/plain'))?.text, '发票抬头 ABC 公司');
  });

  testWidgets('无 OCR（hasText=false）不显示该区', (tester) async {
    await pumpDetailPage(tester,
        overrides: [ocrTextProvider.overrideWith((ref, id) async => null)]);

    await tester.tap(find.byTooltip('详细信息'));
    await tester.pumpAndSettle();

    expect(find.text('OCR 文本'), findsNothing);
  });

  testWidgets('OCR 文本长内容展开/收起', (tester) async {
    final longText = '很长的文本内容' * 100;
    final row = OcrRow(
        photoId: 'p1',
        text: longText,
        density: 0.5,
        nBlocks: 10,
        status: 'done',
        source: 'fc');

    await pumpDetailPage(tester,
        overrides: [ocrTextProvider.overrideWith((ref, id) async => row)]);

    await tester.tap(find.byTooltip('详细信息'));
    await tester.pumpAndSettle();

    // Scroll to find the OCR section
    await tester.fling(find.byType(ListView).last, const Offset(0, -500), 1000);
    await tester.pumpAndSettle();

    expect(find.text('展开全部'), findsOneWidget);
    await tester.tap(find.text('展开全部'));
    await tester.pumpAndSettle();

    // The "收起" button is now off-screen due to expanded content - scroll to bring it into view
    await tester.fling(find.byType(ListView).last, const Offset(0, -200), 500);
    await tester.pumpAndSettle();

    expect(find.text('收起'), findsOneWidget);
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(find.text('展开全部'), findsOneWidget);
  });
}