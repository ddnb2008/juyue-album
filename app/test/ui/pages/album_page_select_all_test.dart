// T3: 全选/取消全选切换测试
// 验证选择模式下全选按钮行为：一点全选当前库全部存活照片，再点清空回选择空态
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/pages/album_page.dart'
    show AlbumPage, selectionModeProvider, selectedIdsProvider;

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmpDir = Directory.systemTemp.createTempSync('album_select_all_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  testWidgets('T3: 全选按钮一点全选再点清空（保持选择模式）', (tester) async {
    // 准备：插入 3 张存活照片
    db.photoMeta.upsert(testPhotoMeta('photo1'));
    db.photoMeta.upsert(testPhotoMeta('photo2'));
    db.photoMeta.upsert(testPhotoMeta('photo3'));

    final container = ProviderContainer(
      overrides: [
        permissionControllerProvider.overrideWith(
          () => FakePermissionController(),
        ),
        appDatabaseProvider.overrideWith((ref) async => db),
        libraryProvider.overrideWith((ref) async {
          return db.photoMeta.listAll();
        }),
      ],
    );

    // 预设选择模式开启
    container.read(selectionModeProvider.notifier).state = true;
    container.read(selectedIdsProvider.notifier).state = {};

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    // 等待异步数据加载
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 验证初始状态：选择模式开启但无选中
    expect(container.read(selectionModeProvider), isTrue);
    expect(container.read(selectedIdsProvider), isEmpty);

    // 找到全选按钮（通过 tooltip 定位）
    final selectAllButton = find.byTooltip('全选');
    expect(selectAllButton, findsOneWidget, reason: '应找到全选按钮');

    // ACT 1: 点击全选
    await tester.tap(selectAllButton);
    await tester.pump(const Duration(milliseconds: 100));

    // ASSERTION 1: 三张照片全部选中
    final selectedIds = container.read(selectedIdsProvider);
    expect(selectedIds.length, equals(3), reason: '全选后应有 3 张选中');
    expect(selectedIds, containsAll(['photo1', 'photo2', 'photo3']));
    expect(container.read(selectionModeProvider), isTrue,
        reason: '选择模式应保持开启');

    // 验证标题显示「已选 3 张」
    expect(find.text('已选 3 张'), findsOneWidget);

    // ACT 2: 再次点击全选（应清空）
    await tester.tap(selectAllButton);
    await tester.pump(const Duration(milliseconds: 100));

    // ASSERTION 2: 选择清空但模式仍开启
    expect(container.read(selectedIdsProvider), isEmpty,
        reason: '再次点击全选应清空选择');
    expect(container.read(selectionModeProvider), isTrue,
        reason: '选择模式应保持开启（不退出）');

    // 验证标题显示「已选 0 张」
    expect(find.text('已选 0 张'), findsOneWidget);

    // PipelineController 的 watchdog Timer.periodic（30s）只能靠 container.dispose
    // （ref.onDispose）取消——addTearDown 晚于 binding 的 pending-timer 检查，
    // 必须在测试体末尾显式释放。
    container.dispose();
  });

  testWidgets('T3: 空库时全选按钮点击无效（保持空选择）', (tester) async {
    // 准备：空库（无照片）
    final container = ProviderContainer(
      overrides: [
        permissionControllerProvider.overrideWith(
          () => FakePermissionController(),
        ),
        appDatabaseProvider.overrideWith((ref) async => db),
        libraryProvider.overrideWith((ref) async => []),
      ],
    );

    container.read(selectionModeProvider.notifier).state = true;
    container.read(selectedIdsProvider.notifier).state = {};

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 找到全选按钮
    final selectAllButton = find.byTooltip('全选');
    expect(selectAllButton, findsOneWidget);

    // ACT: 点击全选（空库）
    await tester.tap(selectAllButton);
    await tester.pump(const Duration(milliseconds: 100));

    // ASSERTION: 选择仍为空（空库时点击无效）
    expect(container.read(selectedIdsProvider), isEmpty,
        reason: '空库时点击全选应保持空选择');
    expect(container.read(selectionModeProvider), isTrue,
        reason: '选择模式应保持开启');

    // 同上：测试体末尾显式释放 container，取消 watchdog 定时器。
    container.dispose();
  });
}

