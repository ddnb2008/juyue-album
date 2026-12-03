import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, mergedLibraryProvider, libraryVersionProvider,
        IngestController, IngestPhase, IngestState, ingestControllerProvider;

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController;

void main() {
  testWidgets('选择模式 AppBar 显示已选数量+取消按钮', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('album_select_mode');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入 2 张照片到数据库
    for (var i = 1; i <= 2; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }

    // 验证数据库有 2 张照片
    final all = db.photoMeta.listAll();
    expect(all.length, equals(2));

    // 构造测试环境
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _IdleIngest()),
      permissionControllerProvider.overrideWith(
          () => FakePermissionController()),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      mergedLibraryProvider.overrideWith((ref) async => [
        testPhotoMeta('p1'),
        testPhotoMeta('p2'),
      ]),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证初始状态：AppBar 显示「相册」，无「已选」文本
    expect(find.text('相册'), findsOneWidget);
    expect(find.textContaining('已选'), findsNothing);

    // 设置选择模式：选中 1 张照片
    container.read(selectedIdsProvider.notifier).state = {'p1'};
    container.read(selectionModeProvider.notifier).state = true;

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证：AppBar 显示「已选 1 张」
    expect(find.textContaining('已选 1 张'), findsOneWidget);

    // 再选中 1 张
    container.read(selectedIdsProvider.notifier).state = {'p1', 'p2'};

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证：AppBar 显示「已选 2 张」
    expect(find.textContaining('已选 2 张'), findsOneWidget);

    // 退出选择模式
    container.read(selectionModeProvider.notifier).state = false;
    container.read(selectedIdsProvider.notifier).state = {};

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证：恢复显示「相册」，无「已选」文本
    expect(find.text('相册'), findsOneWidget);
    expect(find.textContaining('已选'), findsNothing);

    // watchdog Timer.periodic（30s）只能靠 container.dispose 取消——
    // addTearDown 晚于 binding 的 pending-timer 检查，须在测试体末尾显式释放。
    container.dispose();
  });

  testWidgets('T1 批量删除确认后执行软删（deleted=true）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('album_batch_del');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入 3 张照片到数据库
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }

    // 验证初始状态：3 张 deleted=false
    final allBefore = db.photoMeta.listAll();
    expect(allBefore.length, equals(3));
    expect(allBefore.every((m) => m.deleted == false), isTrue);

    // 构造测试环境：模拟选择了 3 张照片进入选择模式
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _IdleIngest()),
      permissionControllerProvider.overrideWith(
          () => FakePermissionController()),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      mergedLibraryProvider.overrideWith((ref) async => [
        // 提供 3 张照片供页面渲染
        testPhotoMeta('p1'),
        testPhotoMeta('p2'),
        testPhotoMeta('p3'),
      ]),
    ]);
    addTearDown(container.dispose);

    // 设置选择模式：选中 3 张照片
    container.read(selectedIdsProvider.notifier).state = {'p1', 'p2', 'p3'};
    container.read(selectionModeProvider.notifier).state = true;

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    // 等待 UI 渲染
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证已进入选择模式，显示「已选 3 张」
    expect(find.textContaining('已选 3 张'), findsOneWidget);

    // 点删除按钮
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 验证对话框出现，含正确文本
    expect(find.text('删除照片？'), findsOneWidget);
    expect(find.text('将删除 3 张照片（进回收站可恢复）'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('确认'), findsOneWidget);

    // 点确认
    await tester.tap(find.text('确认'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 验证：3 张 deleted=true（软删）
    final deleted = db.photoMeta.listDeleted();
    expect(deleted.length, equals(3));
    expect(deleted.any((m) => m.id == 'p1'), isTrue);
    expect(deleted.any((m) => m.id == 'p2'), isTrue);
    expect(deleted.any((m) => m.id == 'p3'), isTrue);

    // 同上：测试体末尾显式释放 container，取消 watchdog 定时器。
    container.dispose();
  });

  testWidgets('T1 批量删除取消后无变化', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('album_batch_cancel');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入 2 张照片到数据库
    for (var i = 4; i <= 5; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }

    // 验证初始状态：2 张 deleted=false
    final allBefore = db.photoMeta.listAll();
    expect(allBefore.length, equals(2));
    expect(allBefore.every((m) => m.deleted == false), isTrue);

    // 构造测试环境：模拟选择了 2 张照片进入选择模式
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _IdleIngest()),
      permissionControllerProvider.overrideWith(
          () => FakePermissionController()),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      mergedLibraryProvider.overrideWith((ref) async => [
        // 提供 2 张照片供页面渲染
        testPhotoMeta('p4'),
        testPhotoMeta('p5'),
      ]),
    ]);
    addTearDown(container.dispose);

    // 设置选择模式：选中 2 张照片
    container.read(selectedIdsProvider.notifier).state = {'p4', 'p5'};
    container.read(selectionModeProvider.notifier).state = true;

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));

    // 等待 UI 渲染
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 验证已进入选择模式，显示「已选 2 张」
    expect(find.textContaining('已选 2 张'), findsOneWidget);

    // 点删除按钮
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 验证对话框出现
    expect(find.text('删除照片？'), findsOneWidget);
    expect(find.text('将删除 2 张照片（进回收站可恢复）'), findsOneWidget);

    // 点取消
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 验证：仍 2 张 deleted=false（无变化）
    final allAfter = db.photoMeta.listAll();
    expect(allAfter.length, equals(2));
    expect(allAfter.every((m) => m.deleted == false), isTrue);
    expect(db.photoMeta.listDeleted(), isEmpty);

    // 同上：测试体末尾显式释放 container，取消 watchdog 定时器。
    container.dispose();
  });

  // H1（handtest-r2 R2-5）：删除确认对话框挂在根 Navigator，旧代码
  // Navigator.pop(context) 用页面 context 解析到分支 Navigator——弹掉
  // 相册页本体（release 黑屏）且 markDeleted 从未执行。本测试用
  // 根+分支双层 Navigator 复现生产结构（ AlbumPage 在分支 Navigator
  // 内、对话框在根 Navigator 上），锁三件事：弹层自关、软删落库、
  // 库版本 bump（网格即时刷新链）。
  testWidgets('H1: 分支 Navigator 下确认删除——弹层自关、软删执行、库版本 bump',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('album_h1_branch_del');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    db.photoMeta.upsert(testPhotoMeta('p1'));

    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _IdleIngest()),
      permissionControllerProvider.overrideWith(
          () => FakePermissionController()),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      mergedLibraryProvider.overrideWith((ref) async => [
            testPhotoMeta('p1'),
          ]),
    ]);
    addTearDown(container.dispose);

    // 生产结构复现：外层 MaterialApp 自带根 Navigator（对话框挂这里），
    // home 位置放一个显式分支 Navigator，AlbumPage 是它唯一路由——
    // 与 go_router StatefulShellRoute 分支同构。
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Navigator(
          onGenerateRoute: (settings) => MaterialPageRoute<dynamic>(
            builder: (_) => AlbumPage(),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    container.read(selectedIdsProvider.notifier).state = {'p1'};
    container.read(selectionModeProvider.notifier).state = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('已选 1 张'), findsOneWidget);
    expect(container.read(libraryVersionProvider), 0);

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('删除照片？'), findsOneWidget);

    await tester.tap(find.text('确认'));
    // 删除链（pop→markDeleted→bump→清选择）+ 弹层退出动画一次 settle。
    await tester.pumpAndSettle();

    // 弹层自身已关（旧代码弹掉分支页面=黑屏且弹层悬空）。
    expect(find.text('删除照片？'), findsNothing);
    // markDeleted 实际执行（旧代码 here 从未到达）。
    expect(db.photoMeta.listDeleted().map((m) => m.id), ['p1']);
    // 库版本 bump → 网格即时刷新链（镜像 _batchFavorite idiom）。
    expect(container.read(libraryVersionProvider), 1);
    // 分支页面未被弹掉：回到非选择态 AppBar「相册」仍在。
    expect(find.text('相册'), findsOneWidget);

    // 同上：测试体末尾显式释放 container，取消 watchdog 定时器。
    container.dispose();
  });

  test('T8 批量收藏单条 SQL IN（N+1 修复）', () async {
    // 真库测试：验证单次 UPDATE 语句批量更新
    final tmp = Directory.systemTemp.createTempSync('batch_fav_test');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入 3 张照片
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }

    // 验证初始收藏状态全为 false
    final before = db.photoMeta.listAll();
    expect(before.every((m) => m.isFavorite == false), isTrue);

    // 批量收藏
    db.photoMeta.setFavoriteBatch(['p1', 'p2', 'p3'], true);

    // 验证：3 张全收藏
    final after = db.photoMeta.listAll();
    expect(after.every((m) => m.isFavorite == true), isTrue);
    expect(db.photoMeta.favoritesCount(), equals(3));
  });

  test('T8 批量移动单条 SQL IN（N+1 修复）', () async {
    // 真库测试：验证批量移动单事务完成
    final tmp = Directory.systemTemp.createTempSync('batch_move_test');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入照片 + 簇数据
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }
    // 创建两个簇（centroid 必填：4 字节 float32 零向量）
    final zeroBlob = Uint8List.fromList([0, 0, 0, 0]);
    db.db.execute('INSERT INTO cluster(cluster_id, size, centroid, created_at) VALUES (?, ?, ?, ?)', ['c1', 2, zeroBlob, 0]);
    db.db.execute('INSERT INTO cluster(cluster_id, size, centroid, created_at) VALUES (?, ?, ?, ?)', ['c2', 0, zeroBlob, 0]);
    // p1/p2 在 c1，p3 在 c2
    db.db.execute('INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, ?)', ['p1', 'c1', 0.1]);
    db.db.execute('INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, ?)', ['p2', 'c1', 0.2]);
    db.db.execute('INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, ?)', ['p3', 'c2', 0.3]);

    // 验证初始状态
    expect(db.clusterDao.memberIds('c1').length, equals(2));
    expect(db.clusterDao.memberIds('c2').length, equals(1));

    // 批量移动 p1/p2/p3 到 c2
    db.clusterDao.reassignPhotoBatch(['p1', 'p2', 'p3'], 'c2');

    // 验证：c1 空（size=0），c2 有 3 张
    expect(db.clusterDao.memberIds('c1'), isEmpty);
    final c2Members = db.clusterDao.memberIds('c2');
    expect(c2Members.length, equals(3));
    expect(c2Members.contains('p1'), isTrue);
    expect(c2Members.contains('p2'), isTrue);
    expect(c2Members.contains('p3'), isTrue);
  });

  test('T8 批量删除单条 SQL IN（N+1 修复）', () async {
    // 真库测试：验证批量软删单事务完成
    final tmp = Directory.systemTemp.createTempSync('batch_del_test');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 插入 4 张照片
    for (var i = 1; i <= 4; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }

    // 验证初始状态：4 张 deleted=false
    final before = db.photoMeta.listAll();
    expect(before.length, equals(4));
    expect(before.every((m) => m.deleted == false), isTrue);

    // 批量软删 p1/p2/p3
    final affected = db.photoMeta.markDeleted(['p1', 'p2', 'p3']);
    expect(affected, equals(3));

    // 验证：3 张 deleted=true（软删），p4 仍 deleted=false
    final deleted = db.photoMeta.listDeleted();
    expect(deleted.length, equals(3));
    expect(deleted.any((m) => m.id == 'p1'), isTrue);
    expect(deleted.any((m) => m.id == 'p2'), isTrue);
    expect(deleted.any((m) => m.id == 'p3'), isTrue);
    expect(deleted.any((m) => m.id == 'p4'), isFalse);
  });
}


/// 2026-11-21：本文件验多选/删除行为，不验扫描——固定空闲摄入态避免
/// MediaStore 测试平台监听让 pumpAndSettle 挂死。
class _IdleIngest extends IngestController {
  @override
  IngestState build() => const IngestState(
      reconciled: true, phase: IngestPhase.idle, hasLibrary: true);

  @override
  void ensureAutoSync() {}

  @override
  void runIncrementalNow() {}
}
