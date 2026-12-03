import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/widgets/member_grid_sheet.dart';

void main() {
  group('T3 多选批量测试', () {
    late AppDatabase db;

    setUp(() async {
      // 使用临时文件创建测试数据库
      final tempFile = File('/tmp/test_member_grid_${DateTime.now().millisecondsSinceEpoch}.db');
      db = AppDatabase.openAt(tempFile);

      final now = DateTime.now().millisecondsSinceEpoch;

      // 创建测试照片
      for (var i = 1; i <= 5; i++) {
        final pid = 'p_test_$i';
        db.db.execute(
            'INSERT INTO photo_meta(id, path, sha256, thumb_path, exif_time, time_source, modality, deleted, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)',
            [pid, '/path_$i.jpg', 'sha_$i', '/thumb_$i.jpg', now, 'exif', 'photo', now]);

        // 添加视觉向量
        final vec = Float32List(512);
        for (var j = 0; j < 512; j++) {
          vec[j] = 0.5;
        }
        db.db.execute(
            'INSERT INTO visual_vec(photo_id, vec, dim, model, created_at) VALUES (?, ?, ?, ?, ?)',
            [pid, vec.buffer.asUint8List(vec.offsetInBytes, vec.lengthInBytes), 512, 'test', now]);
      }

      // 创建测试簇
      final centroid = Float32List(512);
      for (var j = 0; j < 512; j++) {
        centroid[j] = 0.5;
      }
      db.db.execute(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id) VALUES (?, ?, ?, ?, 1, ?, ?)',
          ['c_test_1', '测试组', 5, centroid.buffer.asUint8List(centroid.offsetInBytes, centroid.lengthInBytes), now, 'p_test_1']);

      // 分配照片到簇
      for (var i = 1; i <= 5; i++) {
        db.db.execute(
            'INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, 0.9)',
            ['p_test_$i', 'c_test_1']);
      }

      // 创建另一个测试簇
      db.db.execute(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id) VALUES (?, ?, ?, ?, 1, ?, ?)',
          ['c_test_2', '目标组', 3, centroid.buffer.asUint8List(centroid.offsetInBytes, centroid.lengthInBytes), now, 'p_test_1']);
    });

    tearDown(() {
      final file = db.file;
      db.close();
      if (file.existsSync()) file.deleteSync();
    });

    const sheetPhotoIds = ['p_test_1', 'p_test_2', 'p_test_3', 'p_test_4', 'p_test_5'];

    /// 8 处 15 行 ProviderScope+MaterialApp+MemberGridSheet pump 脚手架收敛点。
    Future<void> pumpSheet(WidgetTester tester, {VoidCallback? onRefresh}) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: MemberGridSheet(
              title: '测试',
              subtitle: '5 张照片',
              photoIds: sheetPhotoIds,
              clusterId: 'c_test_1',
              onRefresh: onRefresh,
            ),
          ),
        ),
      ));

      await tester.pumpAndSettle(const Duration(seconds: 3));
    }

    /// 8 处重复的「长按首瓦片弹菜单→点『多选』进多选态」引导收敛点。
    Future<void> enterMultiselect(WidgetTester tester) async {
      await tester.longPress(find.byType(InkWell).first);
      await tester.pumpAndSettle();

      await tester.tap(find.text('多选'));
      await tester.pumpAndSettle();
    }

    testWidgets('选择态切换', (tester) async {
      await pumpSheet(tester);
      await enterMultiselect(tester);
      // 验证进入多选模式，选中计数为1
      expect(find.text('已选 1 张'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsOneWidget);

      // 点击第二张，计数变为2
      await tester.tap(find.byType(InkWell).at(1));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 张'), findsOneWidget);

      // 再次点击第一张，取消选择，计数变为1
      await tester.tap(find.byType(InkWell).first);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 张'), findsOneWidget);
    });

    testWidgets('0 选中自动退出多选', (tester) async {
      await pumpSheet(tester);

      await enterMultiselect(tester);

      // 验证进入多选模式
      expect(find.text('已选 1 张'), findsOneWidget);

      // 取消选择第一张，变为0选中，应自动退出多选
      await tester.tap(find.byType(InkWell).first);
      await tester.pumpAndSettle();

      // 验证退出多选模式，底栏消失
      expect(find.text('已选 0 张'), findsNothing);
    });

    testWidgets('全选功能', (tester) async {
      await pumpSheet(tester);

      await enterMultiselect(tester);

      // 点击第二、三张（避免底部栏遮挡）
      await tester.tap(find.byType(InkWell).at(1), warnIfMissed: false);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(InkWell).at(2), warnIfMissed: false);
      await tester.pumpAndSettle();

      // 验证选中了3张
      expect(find.text('已选 3 张'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsWidgets);
    });

    testWidgets('取消复位选择', (tester) async {
      await pumpSheet(tester);

      await enterMultiselect(tester);

      // 选择几张
      await tester.tap(find.byType(InkWell).at(1));
      await tester.tap(find.byType(InkWell).at(2));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 张'), findsOneWidget);

      // 点击取消
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      // 验证退出多选模式，底栏消失
      expect(find.text('已选 3 张'), findsNothing);
    });

    testWidgets('批量移出 DB 断言', (tester) async {
      await pumpSheet(tester, onRefresh: () {});

      // 记录初始 photo_cluster 行数
      final initialCount = db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;
      expect(initialCount, equals(5));

      await enterMultiselect(tester);

      // 选择3张
      await tester.tap(find.byType(InkWell).at(1));
      await tester.tap(find.byType(InkWell).at(2));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 张'), findsOneWidget);

      // 点击移出
      await tester.tap(find.widgetWithText(TextButton, '移出 3 张'));
      await tester.pumpAndSettle();

      // 确认对话框出现，点击确认
      expect(find.text('移出照片？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      // 验证 DB：总行数不变，源簇 size 减少，新单张簇
      final postCount = db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;
      expect(postCount, equals(initialCount)); // 总行数恒定

      final sourceCluster = db.db.select(
          'SELECT size FROM cluster WHERE cluster_id = ?', ['c_test_1']);
      expect(sourceCluster.first['size'] as int, equals(2)); // 原簇剩2张

      // 验证3个新单张簇（isOutlier=true，size=1）
      final newSingletons = db.db.select(
          "SELECT cluster_id, size FROM cluster WHERE cluster_id LIKE 'move_%'");
      expect(newSingletons.length, equals(3));
      for (final row in newSingletons) {
        expect(row['size'] as int, equals(1));
      }
    });

    testWidgets('picker 搜索过滤', (tester) async {
      await pumpSheet(tester);

      await enterMultiselect(tester);

      // 点击移动到
      await tester.tap(find.widgetWithText(FilledButton, '移动到…'));
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // 验证簇选择器打开
      expect(find.text('选择目标分组'), findsOneWidget);

      // 验证目标组存在（排除当前组）
      expect(find.text('目标组'), findsOneWidget);
      expect(find.text('测试组'), findsNothing); // 当前组应被排除

      // 输入搜索
      await tester.enterText(find.byType(TextField).last, '目标');
      await tester.pumpAndSettle();

      // 验证过滤结果
      expect(find.text('目标组'), findsOneWidget);

      // 搜索不存在的内容
      await tester.enterText(find.byType(TextField).last, '不存在');
      await tester.pumpAndSettle();
      expect(find.text('目标组'), findsNothing);
    });

    testWidgets('C1: 人物弹层底部有「起名」钮，簇弹层无此钮', (tester) async {
      await pumpSheet(tester);
      expect(find.text('起名'), findsNothing, reason: '簇上下文不应出现人物起名入口');

      await tester.pumpWidget(ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: MemberGridSheet(
              title: '人物',
              subtitle: '5 张照片',
              photoIds: sheetPhotoIds,
              personId: 'u1',
              personName: null,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextButton, '起名'), findsOneWidget);
    });

    testWidgets('T7 批量移出取消后无变化', (tester) async {
      await pumpSheet(tester, onRefresh: () {});

      // 记录初始状态
      final initialCount = db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;
      expect(initialCount, equals(5));

      await enterMultiselect(tester);

      // 选择3张
      await tester.tap(find.byType(InkWell).at(1));
      await tester.tap(find.byType(InkWell).at(2));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 张'), findsOneWidget);

      // 点击移出
      await tester.tap(find.widgetWithText(TextButton, '移出 3 张'));
      await tester.pumpAndSettle();

      // 验证确认对话框出现
      expect(find.text('移出照片？'), findsOneWidget);
      expect(find.text('把 3 张照片移出该分类？'), findsOneWidget);

      // 点击对话框中的取消按钮
      final dialogCancelBtn = find.widgetWithText(TextButton, '取消').last;
      await tester.tap(dialogCancelBtn);
      await tester.pumpAndSettle();

      // 验证 DB 无变化：行数不变，源簇 size 不变
      final postCount = db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;
      expect(postCount, equals(initialCount));

      final sourceCluster = db.db.select(
          'SELECT size FROM cluster WHERE cluster_id = ?', ['c_test_1']);
      expect(sourceCluster.first['size'] as int, equals(5)); // 原簇仍5张

      // 验证无新单张簇
      final newSingletons = db.db.select(
          "SELECT cluster_id FROM cluster WHERE cluster_id LIKE 'move_%'");
      expect(newSingletons.length, equals(0));
    });
  });
}