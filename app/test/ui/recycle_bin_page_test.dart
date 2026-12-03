library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/recycle_bin_page.dart';

import '../helpers/db_kit.dart';

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('trash_page_test');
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
      child: const MaterialApp(home: RecycleBinPage()),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('空回收站显示空态文案', (tester) async {
    await pumpPage(tester);
    expect(find.text('回收站是空的'), findsOneWidget);
  });

  testWidgets('软删两张→列表两项；勾选一张点恢复→回库且列表减一', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('r1'));
    db.photoMeta.upsert(testPhotoMeta('r2'));
    db.photoMeta.markDeleted(['r1', 'r2']);
    await pumpPage(tester);
    expect(find.text('r1.jpg'), findsOneWidget);
    expect(find.text('r2.jpg'), findsOneWidget);

    await tester.tap(find.text('r1.jpg')); // 进多选
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '恢复')); // appBar 动作
    await tester.pumpAndSettle();
    expect(db.photoMeta.listAll().map((m) => m.id), contains('r1'));
    expect(db.photoMeta.listDeleted().map((d) => d.id), ['r2']);
  });

  testWidgets('永久删除走二次确认；确认后转墓碑不回库', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('d1'));
    db.photoMeta.markDeleted(['d1']);
    await pumpPage(tester);
    await tester.tap(find.text('d1.jpg'));
    await tester.pump();
    await tester.tap(find.widgetWithText(OutlinedButton, '永久删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不再显示'), findsOneWidget); // 确认对话框
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(db.photoMeta.listDeleted(), isEmpty);
    expect(db.photoMeta.listAll().map((m) => m.id), isNot(contains('d1')));
  });

  // B5 CRACK-m1purge：回收站页披露「自动清理 N 张」。N=0 不显示；到期清理
  // 后空态与页头都出现固定中文披露行。
  testWidgets('到期清理计数为 0 时不显示披露行', (tester) async {
    await pumpPage(tester);
    expect(find.textContaining('已被自动清理'), findsNothing);
  });

  testWidgets('到期清理后空态披露「自动清理 N 张（不可恢复）」', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.db.execute(
        'UPDATE photo_meta SET deleted = 1, deleted_at = ? WHERE id = ?',
        [DateTime.now().subtract(const Duration(days: 31)).millisecondsSinceEpoch, 'p1']);
    db.photoMeta.purgeExpired();

    await pumpPage(tester);
    expect(find.text('回收站是空的'), findsOneWidget);
    expect(find.textContaining('已被自动清理 1 张'), findsOneWidget);
  });

  testWidgets('列表态页头同样披露自动清理计数', (tester) async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.db.execute(
        'UPDATE photo_meta SET deleted = 1, deleted_at = ? WHERE id = ?',
        [DateTime.now().subtract(const Duration(days: 31)).millisecondsSinceEpoch, 'p1']);
    db.photoMeta.purgeExpired();
    db.photoMeta.upsert(testPhotoMeta('r1'));
    db.photoMeta.markDeleted(['r1']);

    await pumpPage(tester);
    expect(find.textContaining('已被自动清理 1 张'), findsOneWidget);
  });
}
