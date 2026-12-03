// 照片详情页 UI 测试：纠正分类入口跳助手并预填
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';

import '../../helpers/db_kit.dart';

Future<ProviderContainer> pumpDetailPage(WidgetTester tester,
    {required PhotoMeta meta, String? clusterId, String? clusterName, GoRouter? router}) async {
  final tmpDir = Directory.systemTemp.createTempSync('detail_test');
  final dbFile = File('${tmpDir.path}/a.db');
  final db = AppDatabase.openAt(dbFile);
  db.photoMeta.upsert(meta);
  if (clusterId != null) {
    db.db.execute(
        "INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES (?, ?, 1, X'00000000', 0, 0)",
        [clusterId, clusterName ?? 'TestCluster']);
    db.db.execute(
        'INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)',
        [meta.id, clusterId]);
  }
  addTearDown(() => db.close());
  addTearDown(() => tmpDir.deleteSync(recursive: true));

  final container = ProviderContainer(overrides: [
    appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    prefilledPromptProvider.overrideWith((ref) => ''),
  ]);
  addTearDown(container.dispose);

  if (router != null) {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
  } else {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: PhotoDetailPage(photoId: meta.id),
      ),
    ));
  }
  await tester.pumpAndSettle();
  return container;
}

void main() {
  testWidgets('详情页「纠正分类」图标存在', (tester) async {
    await pumpDetailPage(tester, meta: testPhotoMeta('p1'));

    expect(find.byIcon(Icons.drive_file_move_outline), findsOneWidget);
    expect(find.byTooltip('移动到其他分类'), findsOneWidget);
  });

  testWidgets('点击纠正分类跳助手并预填文本含当前在「」', (tester) async {
    final router = GoRouter(
      initialLocation: '/photo/p1',
      routes: [
        GoRoute(
          path: '/photo/:id',
          name: 'photoDetail',
          builder: (context, state) =>
              PhotoDetailPage(photoId: state.pathParameters['id']!),
        ),
        GoRoute(
          path: '/assistant',
          name: 'assistant',
          builder: (context, state) => const AssistantPage(),
        ),
      ],
    );

    await pumpDetailPage(tester,
        meta: testPhotoMeta('p1'),
        clusterId: 'c1',
        clusterName: '海边',
        router: router);

    // 验证 drive_file_move_outline 图标存在
    expect(find.byIcon(Icons.drive_file_move_outline), findsOneWidget);

    // 点击纠正分类按钮
    await tester.tap(find.byIcon(Icons.drive_file_move_outline));
    await tester.pumpAndSettle();

    // 验证已跳转到助手页
    expect(find.text('助手'), findsOneWidget);

    // 验证输入框含预填文本「当前在「」」
    expect(find.textContaining('当前在「'), findsOneWidget);
  });


  testWidgets('详情页「找相似照片」跳助手带参照 id（provider 可消费）', (tester) async {
    final router = GoRouter(
      initialLocation: '/photo/pRef',
      routes: [
        GoRoute(
          path: '/photo/:id',
          name: 'photoDetail',
          builder: (context, state) =>
              PhotoDetailPage(photoId: state.pathParameters['id']!),
        ),
        GoRoute(
          path: '/assistant',
          name: 'assistant',
          builder: (context, state) => const AssistantPage(),
        ),
      ],
    );

    final container = await pumpDetailPage(tester,
        meta: testPhotoMeta('pRef'), router: router);
    await tester.tap(find.byTooltip('找相似照片'));
    await tester.pumpAndSettle();

    final pending = container.read(pendingPhotoReferenceProvider);
    expect(pending?.photoId, 'pRef',
        reason: '跨 tab 参照须落 provider，助手页首轮 send 消费');
    expect(pending?.sessionId, isNotEmpty,
        reason: '参照须绑定会话 id，跨会话不得被劫持');
    // 预填提示已被助手页 build 消费（见 prefilledPromptProvider 既有测试），
    // 这里只断言输入框已带「相似」文案。
    expect(find.textContaining('相似'), findsWidgets);
  });
}