// 相册列表页 UI 测试（BatchC T6）
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/albums_list_page.dart';

void main() {
  testWidgets('空态显示', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('albums_list_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumsListPage()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('暂无相册'), findsOneWidget);
    expect(find.text('agent 整理后会自动创建'), findsOneWidget);
    expect(find.byIcon(Icons.photo_album_outlined), findsOneWidget);
  });

  testWidgets('显示相册网格', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('albums_list_test2');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 准备数据：创建相册 + 添加照片（photo_meta 表，非 photo）
    final now = DateTime.now().millisecondsSinceEpoch;
    db.db.execute(
        'INSERT INTO user_album (album_id, name, created_at) VALUES (?, ?, ?)',
        ['ua_1', '旅行', now]);
    db.db.execute(
        'INSERT INTO photo_meta (id, path, sha256, modality, created_at, thumb_path) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        ['p1', '/path1.jpg', 'sha1', 'photo', now, '/thumb1.jpg']);
    db.db.execute(
        'INSERT INTO album_photo (album_id, photo_id, added_at) VALUES (?, ?, ?)',
        ['ua_1', 'p1', now]);

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumsListPage()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('旅行'), findsOneWidget);
    expect(find.text('1 张'), findsOneWidget);
  });

  testWidgets('长按删除确认对话框', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('albums_list_test3');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final now = DateTime.now().millisecondsSinceEpoch;
    db.db.execute(
        'INSERT INTO user_album (album_id, name, created_at) VALUES (?, ?, ?)',
        ['ua_1', '旅行', now]);
    // 相册需要有照片才会显示（userAlbumsProvider 跳过空相册）
    db.db.execute(
        'INSERT INTO photo_meta (id, path, sha256, modality, created_at) '
        'VALUES (?, ?, ?, ?, ?)',
        ['p1', '/path1.jpg', 'sha1', 'photo', now]);
    db.db.execute(
        'INSERT INTO album_photo (album_id, photo_id, added_at) VALUES (?, ?, ?)',
        ['ua_1', 'p1', now]);

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumsListPage()),
      ),
    );

    await tester.pumpAndSettle();

    // 长按卡片
    await tester.longPress(find.text('旅行'));
    await tester.pumpAndSettle();

    // 确认对话框出现
    expect(find.text('删除相册'), findsOneWidget);
    expect(find.text('确定删除「旅行」吗？照片不会被删除。'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
  });

  testWidgets('删除功能验证（照片不删）', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('albums_list_test4');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    // 准备数据：相册 + 照片
    final now = DateTime.now().millisecondsSinceEpoch;
    db.db.execute(
        'INSERT INTO user_album (album_id, name, created_at) VALUES (?, ?, ?)',
        ['ua_1', '旅行', now]);
    db.db.execute(
        'INSERT INTO photo_meta (id, path, sha256, modality, created_at, thumb_path) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        ['p1', '/path1.jpg', 'sha1', 'photo', now, '/thumb1.jpg']);
    db.db.execute(
        'INSERT INTO album_photo (album_id, photo_id, added_at) VALUES (?, ?, ?)',
        ['ua_1', 'p1', now]);

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: AlbumsListPage(),
          routes: {'/albums/:id': (_) => const Scaffold()},
        ),
      ),
    );

    await tester.pumpAndSettle();

    // 初始状态：相册存在
    expect(find.text('旅行'), findsOneWidget);

    // 长按删除
    await tester.longPress(find.text('旅行'));
    await tester.pumpAndSettle();

    // 点击删除按钮
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    // 验证数据库：① user_album 行消失
    final albums = db.db.select('SELECT * FROM user_album');
    expect(albums.isEmpty, true, reason: 'user_album 行应被删除');

    // ② album_photo 行消失
    final albumPhotos = db.db.select('SELECT * FROM album_photo');
    expect(albumPhotos.isEmpty, true, reason: 'album_photo 行应被删除');

    // ③ photo_meta 数据仍存在（照片本体保留）
    final photos = db.db.select('SELECT * FROM photo_meta WHERE id = ?', ['p1']);
    expect(photos.isNotEmpty, true, reason: '照片元数据应保留');
    expect(photos.first['id'], 'p1');
  });
}