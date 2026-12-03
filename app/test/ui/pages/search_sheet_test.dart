/// T7 直搜快车道 widget 测试：弹层四态（idle/running/error/no_result）+
/// 搜索接线 + 时间 chip 窗口接线（fake controller 全程无真实检索出站）。
/// S7 追加：搜索历史（持久化/去重/清空）+ 零出网捷径（人物精确命中/
/// 文件名通道），捷径逻辑同弹层内同步 DB 查询，无 embedder 出站。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/features/search/search_controller.dart';
import 'package:juyue_album/features/search/search_service.dart'
    show SearchItem, SearchResult;
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/ui/pages/search_sheet.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController;

class FakeAlbumSearchController extends AlbumSearchController {
  FakeAlbumSearchController(this.initial);
  final SearchState initial;
  final calls = <({String query, List<TimeWindow>? windows})>[];
  SearchState? next;

  @override
  SearchState build() => initial;

  @override
  Future<void> search(String query,
      {String? mode, List<TimeWindow>? timeWindows}) async {
    calls.add((query: query, windows: timeWindows));
    final n = next;
    if (n != null) state = n;
  }
}

SearchState stateOf(SearchPhase phase, {SearchResult? result}) =>
    SearchState(phase: phase, result: result);

SearchResult doneResult(List<SearchItem> items) => SearchResult(
      query: '猫',
      verdict: items.isEmpty ? 'no_result' : 'ok',
      items: items,
      imagesSent: 0,
      cacheHits: 0,
      tier: 'tier1',
      degraded: false,
    );

Future<void> pumpSheet(WidgetTester tester, FakeAlbumSearchController fake) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [
      albumSearchControllerProvider.overrideWith(() => fake),
    ],
    child: const MaterialApp(home: Scaffold(body: SearchSheet())),
  ));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeAlbumSearchController fake;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    fake = FakeAlbumSearchController(stateOf(SearchPhase.idle));
  });

  group('直搜弹层四态', () {
    testWidgets('idle 显示中文提示', (tester) async {
      await pumpSheet(tester, fake);
      expect(find.text('输入关键词搜索照片'), findsOneWidget);
    });

    testWidgets('P4: 提交钮写「搜索」，打开后输入框已聚焦', (tester) async {
      await pumpSheet(tester, fake);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextButton, '搜索'), findsOneWidget);
      expect(find.byTooltip('搜索'), findsOneWidget);
      final field = tester.widget<TextField>(find.byType(TextField).first);
      expect(field.focusNode?.hasFocus, isTrue, reason: '首帧后应自动取焦点');
    });

    testWidgets('running 显示转圈', (tester) async {
      await pumpSheet(
          tester, FakeAlbumSearchController(stateOf(SearchPhase.running)));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('error 显示中文文案与重试钮', (tester) async {
      await pumpSheet(
          tester, FakeAlbumSearchController(stateOf(SearchPhase.error)));
      expect(find.text('搜索失败，请重试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    });

    testWidgets('重试钮带原词重发（含窗口）', (tester) async {
      await pumpSheet(tester, fake);
      await tester.enterText(find.byType(TextField), '猫');
      await tester.tap(find.text('近一周'));
      await tester.pump();
      // 无 lastQuery 时 chip 不触发搜索；先手动提交一次
      await tester.tap(find.text('搜索'));
      await tester.pump();
      expect(fake.calls, hasLength(1));

      // 第二次搜索落 error（fake 转发 next）
      fake.next = stateOf(SearchPhase.error);
      await tester.tap(find.text('搜索'));
      await tester.pump();
      expect(find.text('搜索失败，请重试'), findsOneWidget);

      fake.next = null;
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(fake.calls, hasLength(3));
      expect(fake.calls.last.query, '猫');
      expect(fake.calls.last.windows!.single.label, '近一周');
    });

    testWidgets('done 空结果显示 no_result 中文空态', (tester) async {
      await pumpSheet(
          tester,
          FakeAlbumSearchController(
              stateOf(SearchPhase.done, result: doneResult(const []))));
      expect(find.text('没有找到相关照片'), findsOneWidget);
    });

    testWidgets('done 无 result 兜底同一空态', (tester) async {
      await pumpSheet(
          tester, FakeAlbumSearchController(stateOf(SearchPhase.done)));
      expect(find.text('没有找到相关照片'), findsOneWidget);
    });
  });

  group('搜索接线', () {
    testWidgets('输入词提交 → controller.search 收到 query（windows=null）',
        (tester) async {
      await pumpSheet(tester, fake);
      await tester.enterText(find.byType(TextField), '猫');
      await tester.tap(find.text('搜索'));
      await tester.pump();
      expect(fake.calls, hasLength(1));
      expect(fake.calls.single.query, '猫');
      expect(fake.calls.single.windows, isNull);
    });

    testWidgets('空词不搜', (tester) async {
      await pumpSheet(tester, fake);
      await tester.enterText(find.byType(TextField), '   ');
      await tester.tap(find.text('搜索'));
      await tester.pump();
      expect(fake.calls, isEmpty);
    });

    testWidgets('结果网格渲染 photoId 项（db 提供 thumbPath）', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('p1'));
      final okFake = FakeAlbumSearchController(stateOf(SearchPhase.done,
          result: doneResult(const [
            SearchItem(photoId: 'p1', score: 0.9),
            SearchItem(photoId: 'missing', score: 0.8),
          ])));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => okFake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      // 两条结果各一格，网格在（缺 meta 的项渲染占位不崩）
      expect(find.byType(GridView), findsOneWidget);
      expect(find.byType(PhotoImage), findsNWidgets(2));
      db.close();
    });
  });

  group('时间 chip 接线', () {
    testWidgets('点 chip 后重跑带对应时间窗', (tester) async {
      await pumpSheet(tester, fake);
      await tester.enterText(find.byType(TextField), '猫');
      await tester.tap(find.text('搜索'));
      await tester.pump();
      expect(fake.calls.single.windows, isNull);

      await tester.tap(find.text('近一周'));
      await tester.pump();
      expect(fake.calls, hasLength(2));
      final w = fake.calls[1].windows!;
      expect(w, hasLength(1));
      expect(w.single.label, '近一周');
      expect(w.single.start.isBefore(w.single.end), isTrue);
      // 窗口终点≈现在（终点为当下时刻）
      expect(DateTime.now().difference(w.single.end).inMinutes.abs() < 5,
          isTrue);
    });

    testWidgets('多选 chip 合并多窗；全部取消回 null 窗', (tester) async {
      await pumpSheet(tester, fake);
      await tester.enterText(find.byType(TextField), '海边');
      await tester.tap(find.text('搜索'));
      await tester.pump();

      await tester.tap(find.text('今年'));
      await tester.pump();
      expect(fake.calls[1].windows!.single.label, '今年');
      expect(fake.calls[1].windows!.single.start,
          DateTime(DateTime.now().year, 1, 1));

      await tester.tap(find.text('近一月'));
      await tester.pump();
      final two = fake.calls[2].windows!;
      expect(two.map((x) => x.label), containsAll(['今年', '近一月']));

      // 全部取消 → windows 回 null（不过滤）
      await tester.tap(find.text('今年'));
      await tester.pump();
      await tester.tap(find.text('近一月'));
      await tester.pump();
      expect(fake.calls.last.windows, isNull);
    });

    testWidgets('无搜索词时点 chip 只改选中不触发 search', (tester) async {
      await pumpSheet(tester, fake);
      await tester.tap(find.text('近一周'));
      await tester.pump();
      expect(fake.calls, isEmpty);
    });
  });

  group('相册页接线', () {
    testWidgets('AppBar 搜索图标打开弹层（中文 hint 可见）', (tester) async {
      final db = tempDb();
      final sheetFake = FakeAlbumSearchController(stateOf(SearchPhase.idle));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          permissionControllerProvider
              .overrideWith(() => FakePermissionController()),
          albumSearchControllerProvider.overrideWith(() => sheetFake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: AlbumPage()),
      ));
      await tester.pump();

      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      expect(find.byType(SearchSheet), findsOneWidget);
      expect(find.text('猫、发票、海边'), findsOneWidget);
      db.close();
    });
  });

  group('搜索历史（S7）', () {
    test('SearchHistoryStore 去重置顶/封顶 8 条/清空', () async {
      SharedPreferences.setMockInitialValues({});
      final sp = await SharedPreferences.getInstance();
      final h = SearchHistoryStore(sp);
      expect(h.record('猫'), ['猫']);
      expect(h.record('海边'), ['海边', '猫']);
      expect(h.record('猫'), ['猫', '海边']); // 去重置顶，不重复
      for (var i = 0; i < 10; i++) {
        h.record('q$i');
      }
      expect(h.load().length, 8);
      expect(h.load().first, 'q9');
      await h.clear();
      expect(h.load(), isEmpty);
      expect(sp.getStringList('search_history'), isNull);
    });

    test('looksLikeFileName：扩展名尾巴/相机前缀判真，普通词判假', () {
      expect(looksLikeFileName('IMG_1234.jpg'), isTrue);
      expect(looksLikeFileName('DSC09999'), isTrue);
      expect(looksLikeFileName('PXL_20261101_123456.jpg'), isTrue);
      expect(looksLikeFileName('Screenshot_20261113-101010'), isTrue);
      expect(looksLikeFileName('猫、发票、海边'), isFalse);
      expect(looksLikeFileName('p0002'), isFalse);
      expect(looksLikeFileName('照片.日记'), isFalse); // 中文「扩展名」不算
    });

    testWidgets('空输入显示历史 chips，点词即搜且输入非空后隐藏', (tester) async {
      SharedPreferences.setMockInitialValues(
          {'search_history': ['猫', '海边']});
      await pumpSheet(tester, fake);
      expect(find.text('猫'), findsOneWidget);
      expect(find.text('海边'), findsOneWidget);
      expect(find.text('清空历史'), findsOneWidget);
      await tester.tap(find.text('海边'));
      await tester.pump();
      expect(fake.calls.single.query, '海边'); // 点历史词=立即重跑
      expect(find.text('清空历史'), findsNothing); // 输入非空隐藏
    });

    testWidgets('成功搜索写历史（去重置顶）且失败不写，清空钮清 chips 与持久层',
        (tester) async {
      await pumpSheet(tester, fake);

      Future<void> submit(String q) async {
        await tester.enterText(find.byType(TextField), q);
        await tester.tap(find.text('搜索'));
        await tester.pump();
      }

      fake.next = stateOf(SearchPhase.done, result: doneResult(const []));
      await submit('猫');
      fake.next = stateOf(SearchPhase.done, result: doneResult(const []));
      await submit('海边');
      // 失败不写历史
      fake.next = stateOf(SearchPhase.error);
      await submit('坏词');
      await tester.pump();
      final sp = await SharedPreferences.getInstance();
      expect(sp.getStringList('search_history'), ['海边', '猫']);

      // 清空输入 → 历史 chips 显示（最新在前）；点清空 → chips 与持久层全清
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(find.text('海边'), findsOneWidget);
      expect(find.text('猫'), findsOneWidget);
      await tester.tap(find.text('清空历史'));
      await tester.pump();
      expect(find.text('清空历史'), findsNothing);
      expect(sp.getStringList('search_history'), isNull);
    });
  });

  group('零出网捷径（S7）', () {
    void seedPerson(
      AppDatabase db, {
      required String personId,
      required String name,
      required List<String> photoIds,
    }) {
      db.faceDao.insertPerson(PersonRow(
        id: personId,
        name: name,
        centroid: Float32List.fromList(List.filled(8, 0.1)),
        size: photoIds.length,
      ));
      for (final pid in photoIds) {
        db.photoMeta.upsert(testPhotoMeta(pid, thumbPath: '/t_$pid.jpg'));
        db.faceDao.insertFaces([
          FaceRow(
            id: 'f_${personId}_$pid',
            photoId: pid,
            personId: personId,
            vec: Float32List.fromList(List.filled(8, 0.2)),
            score: 0.9,
            bbox: [0, 0, 100, 100],
          ),
        ], photoId: pid);
      }
    }

    Future<void> submit(WidgetTester tester, String q) async {
      await tester.enterText(find.byType(TextField), q);
      await tester.tap(find.text('搜索'));
      await tester.pump();
    }

    testWidgets('唯一人名直出人物照片（向量链未回时已渲染，embedder 零调用）',
        (tester) async {
      final db = tempDb();
      seedPerson(db, personId: 'p0001', name: '小明', photoIds: ['p1', 'p2']);
      // fake.next 不推进 phase：人物照片必须不依赖向量检索结果即可见。
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      await submit(tester, '小明');
      expect(find.text('人物：小明 · 2 张'), findsOneWidget);
      expect(find.byType(PhotoImage), findsNWidgets(2));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(fake.calls, hasLength(1)); // 向量链照常发起（结果在人物区之下）
      db.close();
    });

    testWidgets('重名或无命中不走人物捷径', (tester) async {
      final db = tempDb();
      seedPerson(db, personId: 'p0001', name: '小明', photoIds: ['p1']);
      seedPerson(db, personId: 'p0002', name: '小明', photoIds: ['p2']);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      await submit(tester, '小明'); // 重名=多匹配，不出捷径
      expect(find.textContaining('人物：'), findsNothing);
      await submit(tester, '妈妈'); // 无命中
      expect(find.textContaining('人物：'), findsNothing);
      expect(fake.calls, hasLength(2)); // 向量链照常
      db.close();
    });

    testWidgets('文件名查询走 file_name 通道（向量链未回时已渲染）', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('IMG_1234')); // fileName IMG_1234.jpg
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      await submit(tester, 'IMG_1234.jpg');
      expect(find.byType(GridView), findsOneWidget);
      expect(find.byType(PhotoImage), findsNWidgets(1));
      expect(fake.calls, hasLength(1)); // 向量链照常发起
      db.close();
    });

    testWidgets('done 相文件名命中与向量结果按 id 去重合并', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('IMG_1234'));
      db.photoMeta.upsert(testPhotoMeta('p9'));
      fake.next = stateOf(SearchPhase.done,
          result: doneResult(const [
            SearchItem(photoId: 'p9', score: 0.9),
            SearchItem(photoId: 'IMG_1234', score: 0.8), // 与通道命中重复
          ]));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      await submit(tester, 'IMG_1234.jpg');
      // 通道命中 IMG_1234 + 向量 p9，重复的 IMG_1234 只留一次 → 共 2 格
      expect(find.byType(GridView), findsOneWidget);
      expect(find.byType(PhotoImage), findsNWidgets(2));
      db.close();
    });

    testWidgets('非文件名查询不走文件名通道', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('p9')); // fileName p9.jpg 含 'p9'
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
      await submit(tester, 'p9'); // 无扩展名非相机前缀 → 旁路
      expect(find.byType(GridView), findsNothing);
      expect(find.byType(PhotoImage), findsNothing);
      expect(fake.calls, hasLength(1)); // 向量链照常
      db.close();
    });
  });

  group('降级披露（C1：判官故障候选明示未验证）', () {
    SearchResult degradedResult(List<SearchItem> items) => SearchResult(
          query: '猫',
          verdict: 'degraded',
          items: items,
          imagesSent: 0,
          cacheHits: 0,
          tier: 'vector_only',
          degraded: true,
          cause: 'judge_fail',
        );

    Future<void> pumpWithDb(WidgetTester tester, FakeAlbumSearchController c,
        AppDatabase db) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          albumSearchControllerProvider.overrideWith(() => c),
          appDatabaseProvider.overrideWith((ref) async => db),
        ],
        child: const MaterialApp(home: Scaffold(body: SearchSheet())),
      ));
      await tester.pump();
    }

    testWidgets('degraded=true 显示披露行且网格照常', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('p1'));
      final degFake = FakeAlbumSearchController(stateOf(SearchPhase.done,
          result: degradedResult(const [
            SearchItem(photoId: 'p1', score: 0.9),
          ])));
      await pumpWithDb(tester, degFake, db);
      expect(find.text('网络波动，结果未验证'), findsOneWidget);
      expect(find.byType(GridView), findsOneWidget);
      db.close();
    });

    testWidgets('非降级结果零披露行（非降级路径零变化）', (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('p1'));
      final okFake = FakeAlbumSearchController(stateOf(SearchPhase.done,
          result: doneResult(const [
            SearchItem(photoId: 'p1', score: 0.9),
          ])));
      await pumpWithDb(tester, okFake, db);
      expect(find.text('网络波动，结果未验证'), findsNothing);
      expect(find.byType(GridView), findsOneWidget);
      db.close();
    });
  });
}
