import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import '../../agent/scripted_agent_channel.dart' show ScriptedAgentChannel;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('images_row_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  group('ImagesRow 滚动位保持测试（A6-3）', () {
    testWidgets('详情页返回后保持滚动位置', (tester) async {
      // 准备：创建 8 张照片（可横滚，窄视口需滚）
      final photoIds = <String>[];
      for (var i = 0; i < 8; i++) {
        final id = 'test_id_$i';
        photoIds.add(id);
        db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/test/photo_$i.jpg',
          sha256: 'test_sha_$i',
          modality: MediaModality.photo,
          thumbPath: 'test_thumb_$i.jpg',
        ));
      }

      // 窄视口迫使横滚
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => Future.value(db)),
        ],
      );

      // 模拟路由环境
      final navigatorKey = GlobalKey<NavigatorState>();
      String? tappedId;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            navigatorKey: navigatorKey,
            home: Scaffold(
              body: ImagesRowWidget(
                photoIds: photoIds,
                db: db,
                onTap: (id, ids, index) {
                  tappedId = id;
                  navigatorKey.currentState?.push(
                    MaterialPageRoute(
                      builder: (_) => Scaffold(
                        body: Center(child: Text('详情页 $id')),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // 找到 Scrollable 并获取控制器
      final scrollable = find.byType(Scrollable);
      expect(scrollable, findsOneWidget);

      final scrollController = tester.widget<Scrollable>(scrollable).controller;
      expect(scrollController, isNotNull);

      // 滚动到非零位置
      scrollController!.jumpTo(250.0);
      await tester.pumpAndSettle();

      final offsetBefore = scrollController.offset;
      expect(offsetBefore, greaterThan(0.0), reason: '应已滚动到非零位置');

      // 找到可见的第一个 GestureDetector 并点击
      final visibleGestureDetector = find.byType(GestureDetector).first;
      await tester.tap(visibleGestureDetector);
      await tester.pumpAndSettle();

      // 验证进入详情页（tappedId 被设置）
      expect(tappedId, isNotNull);
      expect(find.text('详情页 $tappedId'), findsOneWidget);

      // 返回
      navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();

      // 验证滚动位置保持（误差 ≤1 逻辑像素）
      final offsetAfter = scrollController.offset;
      expect(
        (offsetAfter - offsetBefore).abs(),
        lessThanOrEqualTo(1.0),
        reason: '返回后滚动位置应保持（误差≤1），实际 offsetAfter=$offsetAfter, offsetBefore=$offsetBefore',
      );
    });

    testWidgets('多个 ImagesRow 实例各自独立保持滚动位', (tester) async {
      // 准备：创建两组照片
      final photoIds1 = <String>[];
      final photoIds2 = <String>[];
      for (var i = 0; i < 6; i++) {
        final id1 = 'row1_id_$i';
        final id2 = 'row2_id_$i';
        photoIds1.add(id1);
        photoIds2.add(id2);
        db.photoMeta.upsert(PhotoMeta(
          id: id1,
          path: '/test/row1_$i.jpg',
          sha256: 'test_sha_row1_$i',
          modality: MediaModality.photo,
          thumbPath: 'test_thumb_row1_$i.jpg',
        ));
        db.photoMeta.upsert(PhotoMeta(
          id: id2,
          path: '/test/row2_$i.jpg',
          sha256: 'test_sha_row2_$i',
          modality: MediaModality.photo,
          thumbPath: 'test_thumb_row2_$i.jpg',
        ));
      }

      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => Future.value(db)),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ImagesRowWidget(
                    photoIds: photoIds1,
                    db: db,
                    onTap: (id, ids, index) {},
                  ),
                  ImagesRowWidget(
                    photoIds: photoIds2,
                    db: db,
                    onTap: (id, ids, index) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // 找到两个 Scrollable（两个 ImagesRow）
      final scrollables = find.byType(Scrollable);
      expect(scrollables, findsNWidgets(2));

      // 获取两个控制器，验证它们是不同的实例
      final controller1 = tester.widget<Scrollable>(scrollables.at(0)).controller!;
      final controller2 = tester.widget<Scrollable>(scrollables.at(1)).controller!;

      expect(identical(controller1, controller2), isFalse,
          reason: '两个 ImagesRow 应有各自独立的 ScrollController');

      // 第一行滚到 200
      controller1.jumpTo(200.0);
      await tester.pump();

      // 第二行滚到 150
      controller2.jumpTo(150.0);
      await tester.pump();

      final offset1 = controller1.offset;
      final offset2 = controller2.offset;

      // 验证两者位置独立，互不影响
      expect(offset1, equals(200.0));
      expect(offset2, equals(150.0));

      // 再滚第一行，第二行不受影响
      controller1.jumpTo(100.0);
      await tester.pump();

      expect(controller1.offset, equals(100.0));
      expect(controller2.offset, equals(150.0),
          reason: '第二行滚动位不受第一行影响');
    });
  });

  group('ImagesRow 连续去重测试（Task 3）', () {
    setUp(() {
      // Upsert test photos so show_photos tool can find them
      for (final id in ['p1', 'p2', 'p3', 'p4']) {
        db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/test/$id.jpg',
          sha256: 'sha_$id',
          modality: MediaModality.photo,
          thumbPath: '/test/thumb_$id.jpg',
        ));
      }
    });

    test('连续两个 LoopViewed 同 ids → 只出一条 ImagesRow', () async {
      final ch = ScriptedAgentChannel(batches: [
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
        ]))],
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc2', 'show_photos', '{"photo_ids":["p1","p2"]}'),
        ]))],
        [AgentStreamEvent(done: AgentCompletion('完成', []))],
      ]);
      final c = AssistantController.forTest(db, ch);
      await c.send('看照片');
      final rows = c.state.entries.whereType<ImagesRow>().toList();
      expect(rows.length, equals(1),
          reason: '连续同 ids 应去重，实际 ${rows.length} 条');
      expect(rows.first.photoIds, equals(['p1', 'p2']));
    });

    test('连续两个 LoopViewed 不同 ids → 两条 ImagesRow', () async {
      final ch = ScriptedAgentChannel(batches: [
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
        ]))],
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc2', 'show_photos', '{"photo_ids":["p3","p4"]}'),
        ]))],
      ]);
      final c = AssistantController.forTest(db, ch);
      await c.send('看照片');
      final rows = c.state.entries.whereType<ImagesRow>().toList();
      expect(rows.length, equals(2),
          reason: '不同 ids 不去重，实际 ${rows.length} 条');
      expect(rows[0].photoIds, equals(['p1', 'p2']));
      expect(rows[1].photoIds, equals(['p3', 'p4']));
    });

    test('同 ids 但中间隔文本 → 两条 ImagesRow（不去重）', () async {
      final ch = ScriptedAgentChannel(batches: [
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
        ]))],
        [
          AgentStreamEvent(contentDelta: '中间文本'),
          AgentStreamEvent(done: AgentCompletion('中间文本', [
            AgentToolCall('tc2', 'show_photos', '{"photo_ids":["p1","p2"]}'),
          ])),
        ],
        [AgentStreamEvent(done: AgentCompletion('结束', []))],
      ]);
      final c = AssistantController.forTest(db, ch);
      await c.send('看照片');
      final rows = c.state.entries.whereType<ImagesRow>().toList();
      expect(rows.length, equals(2),
          reason: '中间隔了文本不去重，实际 ${rows.length} 条');
      expect(rows[0].photoIds, equals(['p1', 'p2']));
      expect(rows[1].photoIds, equals(['p1', 'p2']));
    });

    test('同 ids 但顺序不同 → 两条 ImagesRow（不去重）', () async {
      final ch = ScriptedAgentChannel(batches: [
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
        ]))],
        [AgentStreamEvent(done: AgentCompletion('', [
          AgentToolCall('tc2', 'show_photos', '{"photo_ids":["p2","p1"]}'),
        ]))],
      ]);
      final c = AssistantController.forTest(db, ch);
      await c.send('看照片');
      final rows = c.state.entries.whereType<ImagesRow>().toList();
      expect(rows.length, equals(2),
          reason: '顺序不同不去重，实际 ${rows.length} 条');
      expect(rows[0].photoIds, equals(['p1', 'p2']));
      expect(rows[1].photoIds, equals(['p2', 'p1']));
    });
  });

  group('ImagesRow 视频角标测试（Task 4）', () {
    testWidgets('视频瓦片显示播放钮+时长药丸，照片无角标', (tester) async {
      // 准备：1 视频 + 1 照片
      final videoId = 'video_1';
      final photoId = 'photo_1';
      db.photoMeta.upsert(PhotoMeta(
        id: videoId,
        path: '/test/video.mp4',
        sha256: 'sha_video',
        modality: MediaModality.photo,
        thumbPath: '/test/thumb_video.jpg',
        kind: 'video',
        durationMs: 65000, // 1:05
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: photoId,
        path: '/test/photo.jpg',
        sha256: 'sha_photo',
        modality: MediaModality.photo,
        thumbPath: '/test/thumb_photo.jpg',
        kind: 'image',
      ));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ImagesRowWidget(
              photoIds: [videoId, photoId],
              db: db,
              onTap: (id, ids, index) {},
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // 视频项应有播放钮图标
      expect(find.byIcon(Icons.play_circle_fill), findsOneWidget,
          reason: '视频瓦片应显示播放钮');

      // 视频项应有时长文本 "1:05"
      expect(find.text('1:05'), findsOneWidget,
          reason: '视频瓦片应显示时长药丸 1:05');

      // 照片项不应有播放钮（只找一次=视频的，不是照片的）
      final playIcons = find.byIcon(Icons.play_circle_fill);
      expect(playIcons, findsOneWidget,
          reason: '只有视频显示播放钮，照片不应有');
    });

    testWidgets('视频 durationMs null 只显示播放钮不显示药丸', (tester) async {
      final videoId = 'video_no_dur';
      db.photoMeta.upsert(PhotoMeta(
        id: videoId,
        path: '/test/video_no_dur.mp4',
        sha256: 'sha_video_nd',
        modality: MediaModality.photo,
        thumbPath: '/test/thumb_video_nd.jpg',
        kind: 'video',
        durationMs: null, // null duration
      ));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ImagesRowWidget(
              photoIds: [videoId],
              db: db,
              onTap: (id, ids, index) {},
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // 应有播放钮
      expect(find.byIcon(Icons.play_circle_fill), findsOneWidget);

      // 不应有时长文本（药丸不显示）
      final durationTexts = find.byType(Text).evaluate().where((e) {
        final text = (e.widget as Text).data ?? '';
        return text.contains(':') && text.isNotEmpty;
      });
      expect(durationTexts.isEmpty, isTrue,
          reason: 'durationMs null 时不应显示时长药丸');
    });
  });
  group('ImagesRow 左缘淡出移除测试（T4）', () {
    testWidgets('ShaderMask 渐变=colors 2 元素+stops [0.95,1.0]（左缘全显，右缘滚动提示）', (tester) async {
      db.photoMeta.upsert(PhotoMeta(
        id: 'fade_id_1',
        path: '/test/fade_1.jpg',
        sha256: 'sha_fade_1',
        modality: MediaModality.photo,
        thumbPath: '/test/thumb_fade_1.jpg',
      ));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ImagesRowWidget(
              photoIds: ['fade_id_1'],
              db: db,
              onTap: (id, ids, index) {},
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.byType(ShaderMask), findsOneWidget);
      expect(kImagesRowMaskGradient.colors.length, 2,
          reason: 'colors 应恰为 2 元素（黑→透明），4 停旧档回归即炸');
      expect(kImagesRowMaskGradient.colors.first, Colors.black);
      expect(kImagesRowMaskGradient.colors.last, Colors.transparent);
      expect(kImagesRowMaskGradient.stops, [0.95, 1.0],
          reason: '右缘 5% 淡出=滚动提示，左缘不再淡出');
    });
  });
}
