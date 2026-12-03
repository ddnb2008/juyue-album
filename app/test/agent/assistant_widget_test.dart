import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/agent_session_dao.dart' show AgentSessionRow;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/agent/library_greeting.dart'
    show libraryGreetingProvider;
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:go_router/go_router.dart';

import 'package:juyue_album/ui/pages/photo_grid_page.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';
import '../helpers/ui_kit.dart' show kTinyPng;
import 'assistant_sessions_test.dart' show pollUntil;
import 'scripted_agent_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('空态渲染动态问候 + 场景模板卡 + 输入框可用', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_ui_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // B2-1：四快捷提问只在已入库态出现；种一张活照片保持本用例原意图。
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1', path: '/tmp/p1.jpg', sha256: 's1',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    await tester.pumpWidget(
      ProviderScope(
        overrides: assistantDbOverridesForTest(db),
        child: const MaterialApp(
          home: Scaffold(body: AssistantPage()),
        ),
      ),
    );
    // pumpAndSettle 不可用：Shimmer 有 repeat 动画永不停歇
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    // 已入库问候（B2-1：四快捷提问只在已入库态出现）
    expect(find.textContaining('已有 1 张照片'), findsOneWidget);
    expect(find.text('帮我找重复照片'), findsOneWidget);
    expect(find.text('清理一下截图'), findsOneWidget);
    expect(find.text('去相册页扫描'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('确认卡渲染缩略图（≤6 张 + 超出标注还有 N 张）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 8; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(
        overrides: [
          ...assistantDbOverridesForTest(db),
        ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugAddConfirmCard(
        CleanupProposal([for (var i = 0; i < 8; i++) 'p$i'], '近重复'));
    await tester.pump();
    await tester.pump();
    await tester.pump(); // FutureBuilder 多帧
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('找到 8 张照片，建议删除'), findsOneWidget);
    expect(find.byType(Image), findsNWidgets(6));
    expect(find.byType(PhotoImage), findsNWidgets(6)); // T22：渲染走 PhotoImage
    expect(find.text('查看全部 8 张 →'), findsOneWidget);
    // B3-11：缩略图逐张带读屏标签「第 N 张照片，点击查看」+ button 标志。
    for (var i = 1; i <= 6; i++) {
      final sem = tester.widget<Semantics>(find.byWidgetPredicate((w) =>
          w is Semantics &&
          w.properties.label == '第 $i 张照片，点击查看' &&
          w.properties.button == true));
      expect(sem.properties.label, '第 $i 张照片，点击查看');
      expect(sem.properties.button, isTrue);
    }
  });

  testWidgets('清空会话：有已执行卡时先二次确认，取消保留（T5）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_clear_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '近重复');
    notifier.debugAddConfirmCard(p);
    notifier.executeProposal(p); // p0 真实存在 → executed
    await tester.pump();
    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    expect(find.text('清空会话？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).entries,
        isNotEmpty); // 取消：卡保留
    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).entries, isEmpty);
  });

  testWidgets('清空会话：仅 pending 卡时直接清空不弹框（T5）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_clear2_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier)
        .debugAddConfirmCard(CleanupProposal(['p0'], '近重复')); // pending 不算
    await tester.pump();
    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    expect(find.text('清空会话？'), findsNothing);
    expect(
        container.read(assistantControllerProvider).entries, isEmpty);
  });

  testWidgets('T20：查看全部进复核网格，子集软删后卡已执行且范围=勾选集', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_review_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 8; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: AssistantPage())),
        GoRoute(
          path: '/grid',
          name: 'photoGrid',
          builder: (_, s) {
            final a = s.extra! as PhotoGridArgs;
            return PhotoGridPage(
                title: a.title,
                photoIds: a.photoIds,
                mode: a.mode,
                onConfirmDelete: a.onConfirmDelete);
          },
        ),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    container.read(assistantControllerProvider.notifier).debugAddConfirmCard(
        CleanupProposal([for (var i = 0; i < 8; i++) 'p$i'], '近重复'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 「查看全部 8 张 →」在水平 ListView 内、6 张缩略图之后
    final btn = find.text('查看全部 8 张 →');
    await tester.ensureVisible(btn);
    await tester.pumpAndSettle();
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(find.text('清理复核'), findsOneWidget);

    // 网格页里取消 p3-p7 的默认选中（复核模式默认全选），只保留 p0-p2
    final gridScrollable = find.descendant(
        of: find.byType(PhotoGridPage), matching: find.byType(Scrollable));
    for (var i = 3; i < 8; i++) {
      final cell = find.byKey(ValueKey('grid-cell-p$i'));
      await tester.scrollUntilVisible(cell, 100,
          scrollable: gridScrollable);
      await tester.tap(cell);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('软删 3 张（可恢复）'));
    await tester.pumpAndSettle();

    expect(find.text('已执行 3 张'), findsOneWidget); // 卡翻 executed（撤销锚点）
    expect(db.photoMeta.findById('p0')!.deleted, isTrue);
    expect(db.photoMeta.findById('p3')!.deleted, isFalse); // 未勾选不动

    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(db.photoMeta.findById('p0')!.deleted, isFalse); // 撤销恢复
  });

  testWidgets('B2-4：清空会话文案披露改名/移出撤销消失且回收站可恢复', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b24_clear');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0', path: '/tmp/p0.jpg', sha256: 's0',
        modality: MediaModality.photo, thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '近重复');
    notifier.debugAddConfirmCard(p);
    notifier.executeProposal(p); // p0 真实存在 → executed
    await tester.pump();
    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    expect(find.text('清空会话？'), findsOneWidget);
    expect(find.textContaining('本轮清理与改名/移出相册的「撤销」按钮会消失'), findsOneWidget);
    expect(find.textContaining('已删除的照片仍在回收站、30 天内可在回收站恢复'), findsOneWidget);
    expect(find.textContaining('改名/移出相册的结果会保留但需重新问我才能撤销'), findsOneWidget);
    expect(find.textContaining('近 7 天内「忽略清理建议」的会话记忆会保留'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).entries, isNotEmpty);
  });

  testWidgets('B2-4：删除含已执行卡的会话前追加撤销永久消失提示', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b24_del');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    db.agentSession.save(AgentSessionRow(
        id: 's1', title: '旧会话', createdAt: 1, updatedAt: now,
        data: jsonEncode({'v': 1, 'entries': [
          OrganizeCard(OrganizeProposal(id: 'b24-o', action: 'rename', summary: 's'),
              CardPhase.executed).toJson(),
        ], 'history': []})));
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除会话？'), findsOneWidget);
    expect(find.textContaining('这段对话里的清理/改名/移出撤销按钮会随会话永久删除'), findsOneWidget);
    expect(find.textContaining('照片仍在回收站，改名与移出结果保留但无法从卡片撤销'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(db.agentSession.listAll(), isNotEmpty);
  });

  testWidgets('B2-4：无已执行卡的会话删除仍只显示固定文案', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b24_del2');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    db.agentSession.save(AgentSessionRow(
        id: 's1', title: '旧会话', createdAt: 1,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        data: '{"v":1,"entries":[],"history":[]}'));
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除会话？'), findsOneWidget);
    expect(find.text('删除后这段对话无法恢复（已清理照片不受影响）。'), findsOneWidget);
    expect(find.textContaining('撤销按钮会随会话永久删除'), findsNothing);
  });

  testWidgets('B2-4：已按真实集合撤销的清理卡披露实际恢复张数', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b24_undo');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 2; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i', path: '/tmp/p$i.jpg', sha256: 's$i',
          modality: MediaModality.photo, thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugSetEntries([
      ConfirmCard(CleanupProposal(['p0', 'p1'], 's', id: 'b24-u'),
          CardPhase.undone, executedIds: ['p0']),
    ]);
    await tester.pump();
    expect(find.text('已撤销（本次实际恢复 1 张；未勾选的照片本就没删）'), findsOneWidget);
    expect(find.text('已撤销（照片已恢复）'), findsNothing);
  });

  testWidgets('T21：忽略卡——灰字已忽略、照片不动、清空不弹确认', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_ignore_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(CleanupProposal(['p0'], '近重复'));
    await tester.pump();

    await tester.tap(find.text('忽略'));
    await tester.pump();
    expect(find.text('已忽略'), findsOneWidget);
    expect(find.textContaining('删除 1 张（可在回收站恢复）'), findsNothing);
    expect(db.photoMeta.findById('p0')!.deleted, isFalse);

    // 忽略卡不算可撤销：清空直接清、不弹框
    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    expect(find.text('清空会话？'), findsNothing);
    expect(container.read(assistantControllerProvider).entries, isEmpty);
  });

  testWidgets('会话入口：新建/切换往返内容完整（T25）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_sessions_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    notifier.debugAddConfirmCard(CleanupProposal(['p0'], 'r', id: 'x1'));
    await notifier.send('第一条');
    await tester.pumpAndSettle();
    final idA = container.read(assistantControllerProvider).activeSessionId;

    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建会话'));
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).activeSessionId,
        isNot(idA));
    expect(container.read(assistantControllerProvider).entries, isEmpty);

    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新会话').last); // 列表里切回 idA（标题=新会话）
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).activeSessionId, idA);
    expect(
        container
            .read(assistantControllerProvider)
            .entries
            .whereType<UserBubble>(),
        isNotEmpty);
  });

  testWidgets('缺陷⑦：窄视口下「查看全部」首屏可达（a11y）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_a11y_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // 39 张提案：6 张缩略图 + 按钮；缩窄视口至 400×800 使按钮超出默认可见区
    for (var i = 0; i < 39; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    container.read(assistantControllerProvider.notifier).debugAddConfirmCard(
        CleanupProposal([for (var i = 0; i < 39; i++) 'p$i'], '近重复'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 不执行任何滚动：按钮应在首屏语义树中可见
    expect(find.text('查看全部 39 张 →'), findsOneWidget);
    // 非 pending 相位：渲染「还有 N 张」文本（onReviewAll==null）
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(
        CleanupProposal([for (var i = 0; i < 39; i++) 'p$i'], '近重复',
            id: 'noReview'));
    // 立即把卡切到 executed 相位，使 onReviewAll 回调为 null
    notifier.executeProposal(CleanupProposal(
        [for (var i = 0; i < 39; i++) 'p$i'], '近重复', id: 'noReview'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('还有 33 张'), findsOneWidget);
  });

  testWidgets('删除会话二次确认（T25）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_del_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    db.agentSession.save(AgentSessionRow(
        id: 's1',
        title: '旧会话',
        createdAt: 1,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        data: '{"v":1,"entries":[],"history":[]}'));
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除会话？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(db.agentSession.listAll(), isNotEmpty); // 取消不删
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(db.agentSession.listAll(), isEmpty); // 删后表空（切新会话）
  });

  // ---- Task 6: 缺陷③④ 会话弹层响应式刷新 + 删当前自动关层 ----

  testWidgets('缺陷③：弹层内改名即时刷新（ref.watch 替代 ref.read 快照）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp =
        Directory.systemTemp.createTempSync('assistant_sheet_rename_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // 播种两个会话：sA（活跃）、sB（非活跃）
    final now = DateTime.now().millisecondsSinceEpoch;
    db.agentSession.save(AgentSessionRow(
        id: 'sA',
        title: '会话甲',
        createdAt: 1,
        updatedAt: now,
        data: '{"v":1,"entries":[],"history":[]}'));
    db.agentSession.save(AgentSessionRow(
        id: 'sB',
        title: '会话乙',
        createdAt: 2,
        updatedAt: now + 1,
        data: '{"v":1,"entries":[],"history":[]}'));
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap(); // 加载 sB（updatedAt 最新）
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    // 打开弹层
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    expect(find.text('会话甲'), findsOneWidget);
    expect(find.text('会话乙'), findsOneWidget);
    // 在弹层内点 sA 的改名按钮（sA 是非活跃会话，在列表第二个）
    final editIcons = find.byIcon(Icons.edit_outlined);
    expect(editIcons, findsNWidgets(2));
    // 点第二个 edit（sA 在列表第二个，sB 是 updatedAt 最新排第一）
    await tester.tap(editIcons.at(1));
    await tester.pumpAndSettle();
    expect(find.text('会话改名'), findsOneWidget);
    // 输入新名（定位到 AlertDialog 内的 TextField，避免与主页输入框冲突）
    final dialogField = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField));
    await tester.enterText(dialogField, '会话甲改名');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    // 弹层应即时显示新名（不关闭弹层）
    expect(find.text('会话甲改名'), findsOneWidget);
    expect(find.text('会话甲'), findsNothing);
    // 弹层仍开着
    expect(find.text('会话'), findsWidgets);
  });

  testWidgets('缺陷④：删除当前活跃会话后弹层自动关闭', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp =
        Directory.systemTemp.createTempSync('assistant_sheet_del_active_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    db.agentSession.save(AgentSessionRow(
        id: 'sA',
        title: '会话甲',
        createdAt: 1,
        updatedAt: now,
        data: '{"v":1,"entries":[],"history":[]}'));
    db.agentSession.save(AgentSessionRow(
        id: 'sB',
        title: '会话乙',
        createdAt: 2,
        updatedAt: now + 1,
        data: '{"v":1,"entries":[],"history":[]}'));
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap(); // 活跃=sB
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    // 打开弹层
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    // 删除当前活跃会话 sB（第二个 edit 图标旁边是 delete 图标）
    final deleteIcons = find.byIcon(Icons.delete_outline);
    expect(deleteIcons, findsNWidgets(2));
    // sB 是 updatedAt 最新，排在列表第一个
    await tester.tap(deleteIcons.first);
    await tester.pumpAndSettle();
    expect(find.text('删除会话？'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    // 弹层应自动关闭（Scrim 消失，会话列表不可见）
    expect(find.text('会话甲'), findsNothing);
    expect(find.text('会话乙'), findsNothing);
    // 活跃会话已切到 sA
    expect(container.read(assistantControllerProvider).activeSessionId, 'sA');
  });

  testWidgets('缺陷④：删除非当前会话后弹层保持打开且列表少一行',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp =
        Directory.systemTemp.createTempSync('assistant_sheet_del_other_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    db.agentSession.save(AgentSessionRow(
        id: 'sA',
        title: '会话甲',
        createdAt: 1,
        updatedAt: now,
        data: '{"v":1,"entries":[],"history":[]}'));
    db.agentSession.save(AgentSessionRow(
        id: 'sB',
        title: '会话乙',
        createdAt: 2,
        updatedAt: now + 1,
        data: '{"v":1,"entries":[],"history":[]}'));
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap(); // 活跃=sB
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pumpAndSettle();
    // 打开弹层
    await tester.tap(find.byIcon(Icons.forum_outlined));
    await tester.pumpAndSettle();
    expect(find.text('会话甲'), findsOneWidget);
    expect(find.text('会话乙'), findsOneWidget);
    // 删除非当前会话 sA（第二个 delete 图标）
    final deleteIcons = find.byIcon(Icons.delete_outline);
    expect(deleteIcons, findsNWidgets(2));
    await tester.tap(deleteIcons.at(1)); // sA 在列表第二个
    await tester.pumpAndSettle();
    expect(find.text('删除会话？'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    // 弹层仍开着
    expect(find.text('会话乙'), findsOneWidget);
    expect(find.text('会话甲'), findsNothing); // sA 已删
    // 活跃会话仍是 sB
    expect(container.read(assistantControllerProvider).activeSessionId, 'sB');
  });

  testWidgets('空态模板卡点击即发送：用户气泡出现', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('empty_state_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // B2-1：模板卡只在已入库态出现；种一张活照片保持原意图。
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1', path: '/tmp/p1.jpg', sha256: 's1',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    final ch = ScriptedAgentChannel(
        batches: [
          [AgentStreamEvent(done: AgentCompletion('好的', const []))],
        ],
        throwOn: 2,
        throwWith: StateError('本轮不会再被调用'));
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // 等待 FutureProvider 完成（问候语加载）
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('帮我找重复照片'), findsOneWidget); // 空态模板卡存在
    // 验证 ActionChip 的 onPressed 回调可触发 send（entries 从空变非空）
    expect(container.read(assistantControllerProvider).entries, isEmpty);
    await tester.tap(find.text('帮我找重复照片'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // send 已触发：entries 非空（用户气泡已入列）
    expect(container.read(assistantControllerProvider).entries, isNotEmpty);
    expect(container.read(assistantControllerProvider).entries.first,
        isA<UserBubble>());
  });

  testWidgets('确认卡部分勾选：卡面计数行 + 按钮带张数 + executed 显张数', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_sel_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 3; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    // pending：selIds=['p0','p1']（3 张提案）
    final p = CleanupProposal(['p0', 'p1', 'p2'], '重复');
    notifier.debugAddConfirmCard(p);
    notifier.setCardSelection(p, ['p0', 'p1']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('已勾选 2/3 张'), findsOneWidget);
    expect(find.textContaining('删除 2 张（可在回收站恢复）'), findsOneWidget);
    // 全选语义（selIds=全量）不显示计数行
    final p2 = CleanupProposal(['p0'], '重复');
    notifier.debugAddConfirmCard(p2);
    notifier.setCardSelection(p2, ['p0']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('删除 1 张（可在回收站恢复）'), findsOneWidget);
    // executed：executedIds 计数
    final p3 = CleanupProposal(['p0', 'p1', 'p2'], '重复', id: 'c3');
    notifier.debugAddConfirmCard(p3);
    await tester.pump();
    // 执行前验证照片在库
    expect(db.photoMeta.listAll().map((m) => m.id), containsAll(['p0', 'p1', 'p2']));
    notifier.executeProposal(p3);
    // 执行后验证软删
    expect(db.photoMeta.findById('p0')!.deleted, isTrue);
    expect(db.photoMeta.findById('p1')!.deleted, isTrue);
    expect(db.photoMeta.findById('p2')!.deleted, isTrue);
    await tester.pump();
    // 验证卡片状态：第三张卡（c3）已执行，executedIds=3 张
    final entries = container.read(assistantControllerProvider).entries;
    final c3Card = entries.whereType<ConfirmCard>().firstWhere((c) => c.proposal.id == 'c3');
    expect(c3Card.phase, CardPhase.executed);
    expect(c3Card.executedIds, ['p0', 'p1', 'p2']);
    // 等待 UI 更新完成
    await tester.pumpAndSettle();
    // 直接查找"已执行 3 张"文本（应该在某个 Card 内）
    final executedText = find.text('已执行 3 张');
    // 如果找不到，尝试滚动到可见区域
    if (executedText.evaluate().isEmpty) {
      final scrollable = find.byType(Scrollable).first;
      await tester.drag(scrollable, const Offset(0, -300));
      await tester.pumpAndSettle();
    }
    expect(executedText, findsOneWidget, reason: '应该找到"已执行 3 张"文本');
  });

  testWidgets('A3-1：ViewAll 路径勾选含已软删照片时卡显示真实张数+披露，撤销不复活它', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_a31_widget');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 8; i++) {
      final f = File('${tmp.path}/a$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 'a$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    db.photoMeta.markDeleted(['p7']); // 执行前 p7 已被软删
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: AssistantPage())),
        GoRoute(
          path: '/grid',
          name: 'photoGrid',
          builder: (_, s) {
            final a = s.extra! as PhotoGridArgs;
            return PhotoGridPage(
                title: a.title,
                photoIds: a.photoIds,
                mode: a.mode,
                onConfirmDelete: a.onConfirmDelete);
          },
        ),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(
        CleanupProposal([for (var i = 0; i < 8; i++) 'p$i'], '近重复'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final btn = find.text('查看全部 8 张 →');
    await tester.ensureVisible(btn);
    await tester.pumpAndSettle();
    await tester.tap(btn);
    await tester.pumpAndSettle();
    // 复核网格取消 p3-p6 勾选（默认全选），p7 已软删仍在勾选集里。
    final gridScrollable = find.descendant(
        of: find.byType(PhotoGridPage), matching: find.byType(Scrollable));
    for (var i = 3; i < 7; i++) {
      final cell = find.byKey(ValueKey('grid-cell-p$i'));
      await tester.scrollUntilVisible(cell, 100, scrollable: gridScrollable);
      await tester.tap(cell);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('软删 4 张（可恢复）'));
    await tester.pumpAndSettle();

    expect(find.text('已执行 3 张'), findsOneWidget);
    expect(find.textContaining('其中 1 张已不在相册或未被本次删除，未执行'), findsOneWidget);
    expect(db.photoMeta.findById('p7')!.deleted, isTrue);
    final undo = find.text('撤销');
    await tester.ensureVisible(undo);
    await tester.tap(undo);
    await tester.pumpAndSettle();
    expect(db.photoMeta.findById('p7')!.deleted, isTrue,
        reason: '撤销只恢复本卡真实删除的照片');
    expect(db.photoMeta.findById('p0')!.deleted, isFalse);
  });

  testWidgets('B3-6：空勾选执行与墓碑零恢复都出用户可见披露行，卡面数字可信', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b36_widget');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0', path: '/tmp/p0.jpg', sha256: 's0',
        modality: MediaModality.photo, thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '重复', id: 'b36');
    notifier.debugAddConfirmCard(p);
    await tester.pump();

    // 空集执行：不谎称已清理，卡保持 pending，披露行入界面树
    notifier.executeProposalIds(p, const <String>[]);
    await tester.pump();
    expect(find.text('没有勾选照片，未执行清理'), findsOneWidget);
    expect(find.text('已执行 1 张'), findsNothing);
    expect(find.text('删除 1 张（可在回收站恢复）'), findsOneWidget);
    expect(db.photoMeta.findById('p0')!.deleted, isFalse);

    // 真正执行后转墓碑再撤销：卡保持 executed，披露「保留期」且不出现「已撤销」
    notifier.executeProposalIds(p, ['p0']);
    await tester.pump();
    expect(find.text('已执行 1 张'), findsOneWidget);
    db.db.execute("UPDATE photo_meta SET deleted = 2 WHERE id = 'p0'");
    notifier.undoProposal(p);
    await tester.pump();
    expect(find.text('已过回收站保留期，照片无法撤销恢复'), findsOneWidget);
    expect(find.text('已撤销（本次实际恢复 1 张；未勾选的照片本就没删）'), findsNothing);
    expect(find.text('已执行 1 张'), findsOneWidget);
  });

  testWidgets('StatusPill 带 step 渲染「第 N 步 · 已 Ns」后缀（busy 挂起期间断言）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_step_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final gate = Completer<void>();
    final ch = ScriptedAgentChannel(
      batches: [
        [
          AgentStreamEvent(done: AgentCompletion(null, [
            AgentToolCall('c1', 'library_overview', '{}'),
          ])),
        ],
        [AgentStreamEvent(done: AgentCompletion('好', []))],
      ],
      gateBefore: {2: gate},
    );
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));

    final controller = container.read(assistantControllerProvider.notifier);

    await tester.runAsync(() async {
      controller.send('查一下');

      // Wait for step pill to appear
      await pollUntil(() => controller.state.entries
          .whereType<StatusPill>()
          .where((p) => p.step != null)
          .isNotEmpty);
    });

    await tester.pump();
    expect(find.textContaining('第 1 步'), findsOneWidget);
    expect(find.textContaining('已 '), findsOneWidget);

    await tester.runAsync(() async {
      gate.complete();
      await Future.delayed(Duration(milliseconds: 50));
    });
    await tester.pump();
  });

  testWidgets('无 step 的 pill（完成/出错）不加后缀（回归）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_no_step_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final ch = ScriptedAgentChannel(
        batches: [
          [AgentStreamEvent(done: AgentCompletion('好的', const []))],
        ],
        throwOn: 2,
        throwWith: StateError('不会再调用'));
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));

    final controller = container.read(assistantControllerProvider.notifier);

    await tester.runAsync(() async {
      controller.send('你好');
      // Wait for completion
      await pollUntil(() => !controller.state.busy);
    });

    await tester.pump();
    expect(find.textContaining('第'), findsNothing);
  });

  // ---- Task 3: 整理提案卡 UI 测试 ----

  testWidgets('整理提案卡：pending 显示摘要+执行/取消；executed 显示已执行', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_organize_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // merge proposal with "不可撤销" in summary
    final mergeP = OrganizeProposal(
        id: 'o1', action: 'merge',
        summary: '将把「赶海」合并入「海边」。合并后不可撤销。',
        targetCid: 'c1', targetName: '海边', sources: [('c2', '赶海')]);
    container.read(assistantControllerProvider.notifier)
        .debugAddOrganizeCard(mergeP);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('合并入「海边」'), findsOneWidget);
    expect(find.textContaining('不可撤销'), findsOneWidget);
    expect(find.text('执行'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
  });

  // U3-A8-1: merge 卡带警示图标，rename 卡不带
  testWidgets('merge 卡带红色警示图标（warning_amber），rename 卡不带', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_organize_warning');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // merge proposal - should have warning icon
    final mergeP = OrganizeProposal(
        id: 'o1', action: 'merge',
        summary: '将把「赶海」合并入「海边」。合并后不可撤销。',
        targetCid: 'c1', targetName: '海边', sources: [('c2', '赶海')]);
    container.read(assistantControllerProvider.notifier)
        .debugAddOrganizeCard(mergeP);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // Verify warning icon exists for merge
    expect(find.byIcon(Icons.warning_amber), findsOneWidget);

    // Clear and add rename proposal - should NOT have warning icon
    final notifier = container.read(assistantControllerProvider.notifier);
    final renameP = OrganizeProposal(
        id: 'o2', action: 'rename', summary: '改名',
        targetCid: 'c1', oldName: '海边', newName: '青岛海边');
    notifier.state = AssistantState(entries: [OrganizeCard(renameP, CardPhase.pending)]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // Verify warning icon does NOT exist for rename
    expect(find.byIcon(Icons.warning_amber), findsNothing);
  });

  testWidgets('rename executed 卡有撤销，merge executed 卡无撤销', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_organize_undo');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // rename proposal - add in executed phase to see undo button
    final renameP = OrganizeProposal(
        id: 'o2', action: 'rename', summary: '改名',
        targetCid: 'c1', oldName: '海边', newName: '青岛海边');
    // Use notifier's internal state update (state is final in StateNotifier, but we can emit)
    final notifier = container.read(assistantControllerProvider.notifier);
    // Bypass the normal flow: set state directly with executed card
    notifier.state = AssistantState(entries: [OrganizeCard(renameP, CardPhase.executed)]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('撤销'), findsOneWidget);
    // merge executed - no undo
    final mergeP = OrganizeProposal(
        id: 'o3', action: 'merge', summary: '合并',
        targetCid: 'c1', sources: [('c2', '赶海')]);
    notifier.state = AssistantState(entries: [OrganizeCard(mergeP, CardPhase.executed)]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('撤销'), findsNothing);
  });

  testWidgets('A3-4：跨会话恢复的旧执行清理卡无撤销入口，显示已结束', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_closed_restore');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final p = CleanupProposal(['p1', 'p2'], '重复', id: 'closed-restore-ui');
    db.agentSession.save(AgentSessionRow(
        id: 'old-session',
        title: '旧会话',
        createdAt: 1,
        updatedAt: 2,
        data: jsonEncode({
          'v': 1,
          'entries': [
            {'t': 'u', 'text': '帮我清理'},
            ConfirmCard(p, CardPhase.executed, executedIds: ['p2']).toJson(),
          ],
          'history': <Object?>[],
        })));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    final notifier = container.read(assistantControllerProvider.notifier);
    await notifier.bootstrap();
    notifier.switchSession('old-session');
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('已结束（恢复照片请到回收站）'), findsOneWidget);
    expect(find.text('撤销'), findsNothing);
    expect(find.text('恢复提案'), findsNothing);
    expect(find.text('撤销忽略'), findsNothing);
    expect(
        container
            .read(assistantControllerProvider)
            .entries
            .whereType<ConfirmCard>()
            .single
            .phase,
        CardPhase.closed);
  });

  testWidgets('ignored 相位卡：恢复提案 + 撤销忽略两钮', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_ignored_reopen');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '重复', id: 'test-id');
    notifier.debugAddConfirmCard(p);
    notifier.ignoreProposal(p);
    await tester.pump();

    expect(find.text('已忽略'), findsOneWidget);
    expect(find.text('恢复提案'), findsOneWidget);
    expect(find.text('撤销忽略'), findsOneWidget);

    // Tap "恢复提案" -> card becomes pending
    await tester.tap(find.text('恢复提案'));
    await tester.pump();
    expect(find.textContaining('删除 1 张（可在回收站恢复）'), findsOneWidget); // pending phase button
    expect(find.text('恢复提案'), findsNothing);
  });

  testWidgets('K3：撤销忽略——屏蔽记录在时可点；点后置灰、卡仍已忽略、出提示、记录已删', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_undo_ignore_k3');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '重复', id: 'k3-undo');
    notifier.debugAddConfirmCard(p);
    notifier.ignoreProposal(p);
    await tester.pump();
    await tester.pump();
    final key = ignoredFingerprintKey(p);
    expect(db.agentMemory.get(key), isNotNull, reason: '忽略后屏蔽记录应在');
    OutlinedButton undoButton() => tester.widget<OutlinedButton>(find.ancestor(
        of: find.text('撤销忽略'), matching: find.byType(OutlinedButton)));
    // 记录在：可点；默认描边色（不再是 error 红）。
    expect(undoButton().onPressed, isNotNull);
    expect(undoButton().style, isNull);

    await tester.tap(find.text('撤销忽略'));
    await tester.pump();
    // 点后：置灰、卡相位不变（仍是已忽略）、记录已删、提示语出现。
    expect(undoButton().onPressed, isNull);
    expect(find.text('已忽略'), findsOneWidget);
    expect(find.text('恢复提案'), findsOneWidget);
    expect(
        container
            .read(assistantControllerProvider)
            .entries
            .whereType<ConfirmCard>()
            .single
            .phase,
        CardPhase.ignored);
    expect(db.agentMemory.get(key), isNull);
    expect(find.text('已取消屏蔽：以后再清理时这一批还会出现'), findsOneWidget);
  });

  testWidgets('B3-8：不同理由同组照片——忽略一理由后另一理由仍可出卡且未被屏蔽', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b38_reason_scoped');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final ignored = CleanupProposal(['p0'], '重复截图', id: 'b38-ignored');
    final other = CleanupProposal(['p0'], '同一场景的连拍', id: 'b38-other');
    notifier.debugAddConfirmCard(ignored);
    notifier.ignoreProposal(ignored);
    final ignoredKey = ignoredFingerprintKey(ignored);
    final otherKey = ignoredFingerprintKey(other);
    expect(ignoredKey, isNot(otherKey));
    // 理由 B 的键从未写入——界面查公开函数取自己的键，不会被理由 A 的
    // 屏蔽记录置灰。
    expect(db.agentMemory.get(ignoredKey), isNotNull);
    expect(db.agentMemory.get(otherKey), isNull);
    notifier.debugAddConfirmCard(other);
    await tester.pump();
    await tester.pump();
    // 理由 B 的卡仍可点「忽略」，理由 A 的卡保留「撤销忽略」入口。
    expect(find.text('忽略'), findsWidgets);
    expect(find.text('撤销忽略'), findsOneWidget);
    expect(db.agentMemory.countLike('ignored:%'), 1);
  });

  testWidgets('K3：恢复出的已忽略卡——屏蔽记录已不在，「撤销忽略」置灰', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_undo_ignore_restored_k3');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '重复', id: 'k3-restored');
    notifier.debugAddConfirmCard(p);
    notifier.ignoreProposal(p);
    // 恢复出的会话：卡是已忽略，但屏蔽记录已被删（到期/别处撤销）。
    db.agentMemory.delete(ignoredFingerprintKey(p));
    await tester.pump();
    await tester.pump();
    final btn = tester.widget<OutlinedButton>(find.ancestor(
        of: find.text('撤销忽略'), matching: find.byType(OutlinedButton)));
    expect(btn.onPressed, isNull, reason: '记录不在，按钮置灰');
    expect(find.text('已忽略'), findsOneWidget);
  });

  testWidgets('K3：窄屏 + 1.3 倍字号下已忽略卡的两钮换行不溢出', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_undo_ignore_scale_k3');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // 240 逻辑像素宽：两钮并排（约 250px）放不下——Row 会溢出，Wrap 换行。
    tester.view.physicalSize = const Size(240, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
      child: UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: AssistantPage())),
      ),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(CleanupProposal(['p0'], '重复', id: 'k3-scale'));
    notifier.ignoreProposal(CleanupProposal(['p0'], '重复', id: 'k3-scale'));
    await tester.pump();
    await tester.pump();
    expect(find.text('恢复提案'), findsOneWidget);
    expect(find.text('撤销忽略'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '大字号下不得出现布局溢出');
  });

  testWidgets('ignored 卡：文本回复后再重开（设备 M1 序列）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_ignored_text_reopen');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    // Channel: first call yields proposal, second call yields text-only reply
    final ch = _YieldProposalThenTextChannel();
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith((ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);

    // Step 1: Ask for cleanup -> proposal appears
    await tester.runAsync(() async {
      await notifier.send('清理重复');
    });
    await tester.pump();

    // Step 2: Card is pending
    var cards = container.read(assistantControllerProvider).entries.whereType<ConfirmCard>().toList();
    expect(cards.length, 1);
    expect(cards[0].phase, CardPhase.pending);

    // Step 3: User taps ignore
    notifier.ignoreProposal(cards[0].proposal);
    await tester.pump();
    cards = container.read(assistantControllerProvider).entries.whereType<ConfirmCard>().toList();
    expect(cards[0].phase, CardPhase.ignored);
    expect(find.text('已忽略'), findsOneWidget);

    // Step 4: User asks SAME question -> text reply (no new proposal due to memory)
    await tester.runAsync(() async {
      await notifier.send('清理重复');
    });
    await tester.pump();

    // Should have text reply + the card (still ignored)
    final bubbles = container.read(assistantControllerProvider).entries.whereType<AssistantBubble>().toList();
    expect(bubbles.length, greaterThanOrEqualTo(2));
    cards = container.read(assistantControllerProvider).entries.whereType<ConfirmCard>().toList();
    expect(cards.length, 1, reason: 'Memory should prevent new proposal');
    expect(cards[0].phase, CardPhase.ignored); // Still ignored after text reply

    // Step 5: Scroll to make the "恢复提案" button visible
    // (auto-scroll happens after new entry arrives, so we need to scroll back to the button)
    final buttonFinder = find.text('恢复提案');
    await tester.ensureVisible(buttonFinder);
    await tester.pump();

    await tester.tap(buttonFinder);
    await tester.pump();

    // UI should show pending button
    expect(find.textContaining('删除 1 张（可在回收站恢复）'), findsOneWidget, reason: 'Card should flip to pending after reopen');
    expect(find.text('恢复提案'), findsNothing, reason: 'Reopen button should disappear');
    cards = container.read(assistantControllerProvider).entries.whereType<ConfirmCard>().toList();
    expect(cards[0].phase, CardPhase.pending);
  });

  // #101：带步数的 pill 是轮内瞬态——恢复 blob 后 busy=false 仍渲染
  // 「第 N 步 · 已 Ns」冻结假进度。渲染层兜底：非 busy 不上屏。
  testWidgets('#101: 恢复出的带步数 pill（busy=false）不上屏', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_stale_pill_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // 直接物化一条含带步数 pill 的会话 blob（模拟冻结假进度被持久化）。
    db.agentSession.save(AgentSessionRow(
      id: 'sid-stale',
      title: '旧会话',
      createdAt: 1,
      updatedAt: 2,
      data: jsonEncode({
        'v': 1,
        'entries': [
          {'t': 'u', 'text': 'q'},
          {'t': 's', 'label': '整理中', 'st': 1, 'el': 5},
        ],
        'history': <Object>[],
      }),
    ));
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // forTest override 不带 bootstrap（生产 provider 才 fire-and-forget），
    // 手动触发恢复。
    container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpAndSettle();

    expect(find.textContaining('第 1 步'), findsNothing,
        reason: 'busy=false 的带步数 pill 是冻结假进度，不得上屏');
    expect(find.textContaining('整理中'), findsNothing,
        reason: '瞬态 pill 整体隐藏（非 busy 会话不该残留进行中字样）');
    expect(find.text('q'), findsOneWidget, reason: '会话本体气泡正常渲染');
  });

  // #89：busy 中「清空会话」会被控制器静默吞掉——图标按钮如实禁用。
  // 门接通道内懒创建（真实 zone）：complete 即真续延，绕开 fake-zone
  // Completer 的 pump 依赖。
  testWidgets('#89: busy 中清空会话钮禁用，回合结束后恢复', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_busy_clear_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final ch = _GateChannel();
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));

    final controller = container.read(assistantControllerProvider.notifier);
    await tester.runAsync(() async {
      controller.send('查一下');
      await pollUntil(() => controller.state.busy);
      await pollUntil(() => controller.state.entries
          .whereType<StatusPill>()
          .any((p) => p.step != null)); // 工具轮已跑、第二轮已被门拦下
    });
    await tester.pump();

    final clearBtn = tester.widget<IconButton>(find.ancestor(
        of: find.byIcon(Icons.delete_sweep_outlined),
        matching: find.byType(IconButton)));
    expect(clearBtn.onPressed, isNull, reason: 'busy 中清空是静默 no-op，必须禁用');

    await tester.runAsync(() async {
      ch.release();
      await pollUntil(() => !controller.state.busy);
    });
    await tester.pump();
    final clearBtnAfter = tester.widget<IconButton>(find.ancestor(
        of: find.byIcon(Icons.delete_sweep_outlined),
        matching: find.byType(IconButton)));
    expect(clearBtnAfter.onPressed, isNotNull, reason: '回合结束后清空钮恢复可用');
  });

  testWidgets('T6：带 keep 字段的清理卡显示保留建议行 + 预览行 + 保留选择按钮',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_keep_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 3; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(
      ['p0', 'p1', 'p2'],
      '重复',
      keepIds: const ['p1'],
      keepReasons: const {'p1': '分辨率更高'},
      metadataPreview: '保留建议仅基于本机元数据',
    );
    notifier.debugAddConfirmCard(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 建议保留行：第 2 张（p1 在 photoIds 中索引 1，序号 2）
    expect(find.textContaining('建议保留：第 2 张（分辨率更高）'), findsOneWidget);
    // 元数据预览行
    expect(find.text('保留建议仅基于本机元数据'), findsOneWidget);
    // 保留选择按钮中性文案，张数只由勾选状态行给出
    expect(find.text('保留选择'), findsOneWidget);
  });

  testWidgets('D11-F1：busy 中 pending 提案不渲染保留选择钮（null 回调不可达）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_busy_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 2; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    // 两项提案、keepIds 覆盖除一项外的全部：非 busy 时本应渲染「保留选择」，
    // 因此 busy 态断言能真正锁住 onReviewAll != null 这道门。
    notifier.debugAddConfirmCard(CleanupProposal(
      ['p0', 'p1'],
      '重复',
      keepIds: const ['p0'],
      keepReasons: const {'p0': '分辨率更高'},
      metadataPreview: '保留建议仅基于本机元数据',
    ));
    notifier.debugSetBusy(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('保留选择'), findsNothing,
        reason: 'busy 回调为 null，复核网格不可构造');
    expect(find.textContaining('找到 2 张照片，建议删除'), findsOneWidget);
    notifier.debugSetBusy(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('保留选择'), findsOneWidget,
        reason: '正控：同一提案空闲时复核网格按钮恢复');
  });

  testWidgets('D11-F2：单项提案不渲染比较理由与零删空转控件，执行/忽略保留',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_single_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(CleanupProposal(
      ['p0'],
      '重复',
      keepIds: const ['p0'],
      keepReasons: const {'p0': '仅一张，无需比较'},
      metadataPreview: '保留建议仅基于本机元数据',
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 单项卡没有比较对象：比较状态理由与复核/保留两个零删控件都不渲染。
    expect(find.textContaining('建议保留：'), findsNothing);
    expect(find.textContaining('仅一张，无需比较'), findsNothing);
    expect(find.textContaining('保留选择'), findsNothing);
    expect(find.textContaining('查看全部'), findsNothing);
    // 合法动作不受影响。
    expect(find.text('找到 1 张照片，建议删除'), findsOneWidget);
    await tester.ensureVisible(find.text('找到 1 张照片，建议删除'));
    await tester.pump();
    // B1-7：空勾选按钮自带说明且不可点，不让用户白点。
    expect(find.text('先勾选要清理的照片'), findsOneWidget);
    final emptyButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '先勾选要清理的照片'));
    expect(emptyButton.onPressed, isNull);
    expect(find.textContaining('删除 0 张（可在回收站恢复）'), findsNothing);
    expect(find.text('忽略'), findsOneWidget);
  });

  testWidgets('B1-7：勾选 1 张时删除钮写明张数且可点', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_one_sel_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    final p = CleanupProposal(['p0'], '重复');
    notifier.debugAddConfirmCard(p);
    notifier.setCardSelection(p, ['p0']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('删除 1 张（可在回收站恢复）'), findsOneWidget);
    final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '删除 1 张（可在回收站恢复）'));
    expect(button.onPressed, isNotNull);
    expect(find.text('先勾选要清理的照片'), findsNothing);
  });

  testWidgets('D11-F3：多项 pending 非 busy 保留选择钮仍显示（回归锁）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_multi_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 3; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugAddConfirmCard(CleanupProposal(
      ['p0', 'p1', 'p2'],
      '重复',
      keepIds: const ['p1'],
      keepReasons: const {'p1': '分辨率更高'},
      metadataPreview: '保留建议仅基于本机元数据',
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('建议保留：第 2 张（分辨率更高）'), findsOneWidget);
    expect(find.text('保留选择'), findsOneWidget);
    await tester.ensureVisible(find.text('保留选择'));
    await tester.pump();
    expect(find.textContaining('删除 2 张（可在回收站恢复）'), findsOneWidget);
    expect(find.text('忽略'), findsOneWidget);
  });

  testWidgets('T6：旧形态清理卡不显示新增文案（回归锁）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_legacy_card_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 2; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    // 旧形态：无 keepIds/keepReasons/metadataPreview
    notifier.debugAddConfirmCard(CleanupProposal(['p0', 'p1'], '重复'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 新增文案全部不出现
    expect(find.textContaining('建议保留：'), findsNothing);
    expect(find.text('保留建议仅基于本机元数据'), findsNothing);
    expect(find.textContaining('保留选择'), findsNothing);
    // 既有元素仍在
    expect(find.text('找到 2 张照片，建议删除'), findsOneWidget);
    expect(find.byType(PhotoImage), findsNWidgets(2));
  });

  // ---- T-B3 候选消歧卡 UI（合成 ids） ----
  testWidgets('T-B3：pending 消歧卡渲染分组缩略图与中文提问', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_disambig_ui_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 4; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'SYNTH-DQ-UI-$i',
          path: '/tmp/syn-$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier)
        .injectDisambiguationForProbe([
      ['SYNTH-DQ-UI-0', 'SYNTH-DQ-UI-1', 'SYNTH-DQ-UI-2'],
      ['SYNTH-DQ-UI-3'],
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 窄化：默认一行——原因披露 +「共 N 组」+「展开」，零缩略图零分组。
    expect(find.text('$kDisambigReason 共 2 组'), findsOneWidget);
    expect(find.text('展开'), findsOneWidget);
    expect(find.byType(ImagesRowWidget), findsNothing);
    expect(find.byType(PhotoImage), findsNothing);
    await tester.tap(find.text('展开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('第 1 组'), findsOneWidget);
    expect(find.text('第 2 组'), findsOneWidget);
    expect(find.byType(ImagesRowWidget), findsNWidgets(2));
    // 第一行 3 张 + 第二行 1 张：展开后才走 PhotoImage 既有缩略图通道。
    expect(find.byType(PhotoImage), findsNWidgets(4));
  });

  testWidgets('B3-7：过期披露行与 ignored 消歧卡同屏显示（灰卡有解释）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_expired_disambig_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: [...assistantDbOverridesForTest(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      DisambigCard([['SYNTH-EXP-UI-0']], CardPhase.ignored),
      SystemNoteEntry(kDisambigExpiredNote),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text(kDisambigExpiredNote), findsOneWidget);
    expect(find.text('已忽略'), findsOneWidget);
    expect(find.text('展开'), findsNothing,
        reason: 'ignored 卡仍不可点，披露不改卡相位');
  });

  test('T-B3：busy/executed 时 chooseDisambigGroup 双闸拦住，无第二轮调用', () async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_disambig_gate_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final calls = <List<WireMessage>>[];
    final c = AssistantController.forTest(
        db,
        ScriptedAgentChannel(
            batches: const [
              [AgentStreamEvent(done: AgentCompletion('续答', []))]
            ],
            recordCallsTo: calls),
        nameChannel: ScriptedAgentChannel(batches: const []));
    await c.bootstrap();
    c.injectDisambiguationForProbe([
      ['SYNTH-DQ-GATE']
    ]);
    final card = c.state.entries.whereType<DisambigCard>().single;
    expect(card.phase, CardPhase.pending);
    c.debugSetBusy(true);
    await c.chooseDisambigGroup(card, 0);
    expect(calls, isEmpty);
    expect(c.state.entries.whereType<DisambigCard>().single.phase,
        CardPhase.pending);
    c.debugSetBusy(false);
    // pending 非 busy：选组走专用入口恰一调用。
    await c.chooseDisambigGroup(card, 0);
    expect(calls, hasLength(1));
    expect(c.state.entries.whereType<DisambigCard>().single.phase,
        CardPhase.executed);
    // executed 后再点：同一卡不再触发第二轮。
    await c.chooseDisambigGroup(card, 0);
    expect(calls, hasLength(1));
  });

  // E2/#58+#139：UI actionable 门红测——busy/executed 时点缩略图必须 no-op。
  // onChoose 记录器绕过 controller 双闸，直接锁 UI 层：摘掉
  // DisambigCardView 的 `if (!actionable) return;` 会让两个负例变红。
  testWidgets('E2：busy/executed 消歧卡点缩略图不触发选组（UI actionable 门）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_disambig_gate_ui_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final chosen = <int>[];
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    Widget cardFor(CardPhase phase, bool busy) => UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: DisambigCardView(
                groups: [
                  ['SYNTH-DQ-UI-GATE-0'],
                  ['SYNTH-DQ-UI-GATE-1'],
                ],
                phase: phase,
                actionable: phase == CardPhase.pending && !busy,
                onChoose: chosen.add,
              ),
            ),
          ),
        );

    // busy：pending 卡无展开入口；残留的门内点击也被 actionable 早退吞掉。
    await tester.pumpWidget(cardFor(CardPhase.pending, true));
    await tester.pump();
    expect(find.text('展开'), findsNothing);
    expect(find.byType(ImagesRowWidget), findsNothing);
    expect(chosen, isEmpty);

    // 空闲正控：展开 -> 缩略图行出现，点击回调记录组号 0（点击通道通）。
    await tester.pumpWidget(cardFor(CardPhase.pending, false));
    await tester.pump();
    await tester.tap(find.text('展开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(ImagesRowWidget), findsNWidgets(2));
    tester.widget<ImagesRowWidget>(find.byType(ImagesRowWidget).first)
        .onTap('SYNTH-DQ-UI-GATE-0', ['SYNTH-DQ-UI-GATE-0'], 0);
    await tester.pump();
    expect(chosen, [0]);

    // executed：窄化后卡无展开入口；确认无新选择产生。
    await tester.pumpWidget(cardFor(CardPhase.executed, false));
    await tester.pump();
    expect(find.text('已选组'), findsOneWidget);
    expect(find.text('展开'), findsNothing);
    expect(chosen, [0], reason: 'executed 卡不可再次选组');
  });

  // E2/#58 内闸红测：actionable=false 时，弹层缩略图点击必须被吞。
  testWidgets('E2：actionable=false 时弹层缩略图点击不触发 onChoose',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_disambig_inner_gate_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final chosen = <int>[];
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    final gatedView = DisambigCardView(
      groups: [
        ['SYNTH-DQ-UI-GATE-INNER'],
      ],
      phase: CardPhase.pending,
      actionable: false,
      onChoose: chosen.add,
    );
    final gatedKey = GlobalKey();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Scaffold(body: KeyedSubtree(key: gatedKey, child: gatedView)),
      ),
    ));
    await tester.pump();
    // 用公开 seam 展示弹层，模拟 busy 后仍残留在屏上的卡片。
    gatedView.showDisambigGroupsForTest(
        gatedKey.currentContext!, container.read(appDatabaseProvider).valueOrNull);
    await tester.pump();
    expect(find.byType(ImagesRowWidget), findsOneWidget);
    tester.widget<ImagesRowWidget>(find.byType(ImagesRowWidget).first)
        .onTap('SYNTH-DQ-UI-GATE-INNER', ['SYNTH-DQ-UI-GATE-INNER'], 0);
    await tester.pump();
    expect(chosen, isEmpty,
        reason: 'busy/executed 的 ImagesRowWidget.onTap 内闸必须吞掉选择');
  });

  testWidgets('T-B3：缩略图点击经 adapter 触发 chooseDisambigGroup(card, 组号)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_disambig_tap_test');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 3; i++) {
      final f = File('${tmp.path}/t$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'SYNTH-DQ-TAP-$i',
          path: '/tmp/syn-tap-$i.jpg',
          sha256: 'st$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
      assistantControllerProvider.overrideWith((ref) {
        final c = AssistantController.forTest(
            db,
            ScriptedAgentChannel.single(
                [AgentStreamEvent(done: AgentCompletion('续答', []))]),
            nameChannel: ScriptedAgentChannel(batches: const []));
        c.bootstrap();
        return c;
      }),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.injectDisambiguationForProbe([
      ['SYNTH-DQ-TAP-0'],
      ['SYNTH-DQ-TAP-1', 'SYNTH-DQ-TAP-2'],
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('展开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 弹层内容超出测试画布（800×600），合成 tap 命中不在视口内；
    // 直接触发 ImagesRowWidget.onTap 验证 adapter -> chooseDisambigGroup 接线。
    final row = tester.widget<ImagesRowWidget>(
        find.byType(ImagesRowWidget).first);
    row.onTap('SYNTH-DQ-TAP-0', ['SYNTH-DQ-TAP-0'], 0);
    await tester.pump();
    final state = container.read(assistantControllerProvider);
    expect(
        state.entries.whereType<DisambigCard>().single.phase,
        CardPhase.executed);
    expect(state.entries.whereType<UserBubble>().last.text, '选第 1 组');
  });
  testWidgets('S7：人物合并卡渲染双方活成员缩略图，无成员侧给中文空态', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_person_thumbs');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/t0.png')..writeAsBytesSync(kTinyPng);
    db.photoMeta.upsert(PhotoMeta(
        id: 'p0',
        path: '/tmp/p0.jpg',
        sha256: 's0',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        thumbPath: f.path));
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/tmp/p1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        deleted: true));
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugAddOrganizeCard(
        OrganizeProposal(
          id: 'o-person',
          action: 'merge_persons',
          summary: '合并两个人物',
          targetPersonId: 'p0001',
          // p1 已软删：工具侧本应滤掉；页面再按活行查一次，不得渲染其图。
          memberPhotoIds: const ['p0', 'p1'],
          dropMemberPhotoIds: const [],
        ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.ensureVisible(find.text('合并两个人物'));
    await tester.pump();
    expect(find.byType(PhotoImage, skipOffstage: false), findsOneWidget);
    expect(find.text('该人物暂无可用照片', skipOffstage: false), findsOneWidget);
  });

  testWidgets('S7：拆分卡两侧都有活成员时渲染两组缩略图', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_split_thumbs');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (final id in ['p0', 'p1']) {
      final f = File('${tmp.path}/$id.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
          thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugAddOrganizeCard(
        OrganizeProposal(
          id: 'o-split',
          action: 'split_person',
          summary: '拆分人物',
          targetPersonId: 'p0001',
          splitPhotoIds: const ['p1'],
          memberPhotoIds: const ['p0'],
          dropMemberPhotoIds: const ['p1'],
        ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.ensureVisible(find.text('拆分人物'));
    await tester.pump();
    expect(find.byType(PhotoImage), findsNWidgets(2));
    expect(find.text('该人物暂无可用照片'), findsNothing);
  });

  // A2-2：四类 failed 卡——用 debugSetEntries 播种（debugAdd* 只能种 pending）。
  testWidgets('A2-2：failed ConfirmCard 显示「本轮未完成，提案未执行」且无可点项',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_failed_confirm_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      ConfirmCard(CleanupProposal(['p1'], '测试', id: 'a2-2-failed-ui'),
          CardPhase.failed),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成，提案未执行'), findsOneWidget);
    expect(find.text('恢复提案'), findsNothing);
    expect(find.text('撤销忽略'), findsNothing);
    expect(find.text('撤销'), findsNothing);
    expect(find.text('忽略'), findsNothing);
  });

  testWidgets('A2-2：failed OrganizeCard 显示「本轮未完成」且无执行钮',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_failed_organize_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      OrganizeCard(
          OrganizeProposal(id: 'a2-2-o', action: 'rename', summary: '测试整理'),
          CardPhase.failed),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成'), findsOneWidget);
    expect(find.text('执行'), findsNothing);
  });

  testWidgets('A3-3：failed OrganizeCard 卡面本轮未完成，点击不执行且相位不变',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp =
        Directory.systemTemp.createTempSync('assistant_a33_failed_organize_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final p = OrganizeProposal(
        id: 'a3-3-failed-o', action: 'rename', summary: '测试整理');
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugSetEntries([OrganizeCard(p, CardPhase.failed)]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成'), findsOneWidget);
    expect(find.text('执行'), findsNothing);
    // 点卡面正文/任何可点区域都不触发执行；相位保持 failed。
    await tester.tap(find.text('本轮未完成'));
    await tester.pump();
    expect(notifier.state.entries.whereType<OrganizeCard>().single.phase,
        CardPhase.failed);
    expect(find.text('执行'), findsNothing);
  });

  testWidgets('A2-2：failed ShareCard 显示「本轮未完成，未调起分享」且无分享钮',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_failed_share_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      ShareCard(ShareProposal(id: 'a2-2-s', photoIds: const ['p1']),
          CardPhase.failed),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成，未调起分享'), findsOneWidget);
    expect(find.text('分享'), findsNothing);
  });

  testWidgets('A3-3：failed ShareCard 卡面本轮未完成未调起分享，点击无任何回调且相位不变',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp =
        Directory.systemTemp.createTempSync('assistant_a33_failed_share_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    final p = ShareProposal(id: 'a3-3-failed-s', photoIds: const ['p1']);
    final notifier = container.read(assistantControllerProvider.notifier);
    notifier.debugSetEntries([ShareCard(p, CardPhase.failed)]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成，未调起分享'), findsOneWidget);
    expect(find.text('分享'), findsNothing);
    // 卡面无分享回调：点正文不触发任何执行，相位仍 failed。
    await tester.tap(find.text('本轮未完成，未调起分享'));
    await tester.pump();
    expect(notifier.state.entries.whereType<ShareCard>().single.phase,
        CardPhase.failed);
    expect(find.text('分享'), findsNothing);
    expect(find.text('分享中'), findsNothing);
  });

  testWidgets('B3-11：ShareCard 缩略图逐张带读屏标签', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b311_share_sem');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (var i = 0; i < 2; i++) {
      final f = File('${tmp.path}/s$i.png')..writeAsBytesSync(kTinyPng);
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i', path: '/tmp/p$i.jpg', sha256: 's$i',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16), thumbPath: f.path));
    }
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      ShareCard(ShareProposal(id: 'b311-share', photoIds: const ['p0', 'p1']),
          CardPhase.pending),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    for (var i = 1; i <= 2; i++) {
      final sem = tester.widget<Semantics>(find.byWidgetPredicate((w) =>
          w is Semantics &&
          w.properties.label == '第 $i 张照片，点击查看' &&
          w.properties.button == true));
      expect(sem.properties.label, '第 $i 张照片，点击查看');
      expect(sem.properties.button, isTrue);
    }
  });

  testWidgets('A2-2：failed DisambigCard 显示「本轮未完成」且无可点项',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_failed_disambig_ui');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    container.read(assistantControllerProvider.notifier).debugSetEntries([
      DisambigCard([['p1']], CardPhase.failed),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('本轮未完成'), findsOneWidget);
    expect(find.text('展开'), findsNothing);
  });

  testWidgets('B2-1 空库：只显示「去相册页扫描」chip，四快捷提问不渲染，点击导航相册页',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b21_empty');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    var navigated = 0;
    final router = GoRouter(
      initialLocation: '/chat',
      routes: [
        GoRoute(
            path: '/chat',
            builder: (_, _) => const Scaffold(body: AssistantPage())),
        GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
                body: Text('navigated:${++navigated}'))),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('先到相册页点「扫描照片」'), findsOneWidget);
    expect(find.text('去相册页扫描'), findsOneWidget);
    for (final p in [
      '帮我找重复照片',
      '清理一下截图',
      '把上个月的照片整理成相册',
      '库里现在有多少张照片？'
    ]) {
      expect(find.text(p), findsNothing);
    }
    await tester.tap(find.text('去相册页扫描'));
    await tester.pumpAndSettle();
    expect(navigated, 1); // context.go('/') 真正导航
    expect(container.read(assistantControllerProvider).entries, isEmpty);
  });

  testWidgets('B2-1 问候 provider 出错：显示资料库暂不可用，不再空白', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b21_error');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
      libraryGreetingProvider.overrideWith((ref) =>
          Future<String>.error(StateError('库打不开'), StackTrace.empty)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('资料库暂不可用，请重开 App 或稍后再试'), findsOneWidget);
  });

  testWidgets('B2-1 已入库：四条原 chip 逐字保留、无扫描引导 chip、点击仍走 send',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b21_nonempty');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1', path: '/tmp/p1.jpg', sha256: 's1',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    final ch = ScriptedAgentChannel(
        batches: [
          [AgentStreamEvent(done: AgentCompletion('好的', const []))],
        ],
        throwOn: 2,
        throwWith: StateError('本轮不会再被调用'));
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('去相册页扫描'), findsNothing);
    for (final p in [
      '帮我找重复照片',
      '清理一下截图',
      '把上个月的照片整理成相册',
      '库里现在有多少张照片？'
    ]) {
      expect(find.text(p), findsOneWidget);
    }
    await tester.tap(find.text('帮我找重复照片'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(container.read(assistantControllerProvider).entries, isNotEmpty);
    expect(container.read(assistantControllerProvider).entries.first,
        isA<UserBubble>());
  });

  testWidgets('B1-6 空库问候说明扫描入口，扫描引导 chip 与门槛措辞同屏',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_b16_empty');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: assistantDbOverridesForTest(db),
        child: const MaterialApp(home: Scaffold(body: AssistantPage())),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('相册还是空的——先到相册页点「扫描照片」'), findsOneWidget);
    expect(find.text('去相册页扫描'), findsOneWidget);
  });

  testWidgets('B1-3 本地档已入库：零 chip 触发 send()、仅库空扫描引导 chip 保留导航',
      (tester) async {
    // 已入库态：云端档下四条 chip 会 send()；本地档一律不渲染、输入框禁用。
    SharedPreferences.setMockInitialValues({'active_mode': 'local'});
    expect(await ActiveModePrefs.displayCurrent(), ActiveMode.local);
    final tmp = Directory.systemTemp.createTempSync('assistant_b13_local');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1', path: '/tmp/p1.jpg', sha256: 's1',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    final ch = ScriptedAgentChannel(
        batches: [
          [AgentStreamEvent(done: AgentCompletion('不会走到这里', const []))],
        ],
        throwOn: 2,
        throwWith: StateError('本地档入口禁用后不应有第二轮'));
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith(
          (ref) => AssistantController.forTest(db, ch)),
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    var navigated = 0;
    final router = GoRouter(
      initialLocation: '/chat',
      routes: [
        GoRoute(
            path: '/chat',
            builder: (_, _) => const Scaffold(body: AssistantPage())),
        GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
                body: Text('navigated:${++navigated}'))),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    for (final p in [
      '帮我找重复照片',
      '清理一下截图',
      '把上个月的照片整理成相册',
      '库里现在有多少张照片？'
    ]) {
      expect(find.text(p), findsNothing); // 零 chip 触发 send()
    }
    expect(find.text('去相册页扫描'), findsNothing); // 已入库态无 scan chip
    expect(container.read(assistantControllerProvider).entries, isEmpty);
    final tf = tester.widget<TextField>(find.byType(TextField));
    expect(tf.enabled, isFalse);
    expect(tf.decoration!.hintText, '本地模式下助手对话暂不可用，请切换到云端模式');
    expect(find.byIcon(Icons.send), findsOneWidget);
    expect(tester.widget<IconButton>(find.ancestor(of: find.byIcon(Icons.send), matching: find.byType(IconButton))).onPressed, isNull);
  });

  testWidgets('B1-3 本地档空库：扫描引导 chip 保留可导航、零提问 chip',
      (tester) async {
    SharedPreferences.setMockInitialValues({'active_mode': 'local'});
    expect(await ActiveModePrefs.displayCurrent(), ActiveMode.local);
    final tmp = Directory.systemTemp.createTempSync('assistant_b13_local_empty');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    var navigated = 0;
    final router = GoRouter(
      initialLocation: '/chat',
      routes: [
        GoRoute(
            path: '/chat',
            builder: (_, _) => const Scaffold(body: AssistantPage())),
        GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
                body: Text('navigated:${++navigated}'))),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('先到相册页点「扫描照片」'), findsOneWidget);
    expect(find.text('去相册页扫描'), findsOneWidget);
    for (final p in [
      '帮我找重复照片',
      '清理一下截图',
      '把上个月的照片整理成相册',
      '库里现在有多少张照片？'
    ]) {
      expect(find.text(p), findsNothing);
    }
    await tester.tap(find.text('去相册页扫描'));
    await tester.pumpAndSettle();
    expect(navigated, 1);
    expect(container.read(assistantControllerProvider).entries, isEmpty);
  });

  testWidgets('B2-3：建议引用的图行折叠时豁免，引用序号仍指得到', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('assistant_suggest_fold');
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
        overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    container.read(assistantControllerProvider.notifier).state = AssistantState(
      entries: [
        UserBubble('找找'),
        StatusPill('正在思考…'),
        ImagesRow(['p1', 'p2']),
        SuggestActionEntry('可把上面第 2 张合并成相册『甲』 · r',
            photoIds: ['p2'], albumName: '甲'),
        AssistantBubble('这两张是海边。'),
      ],
    );
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 被引用的非末图行不被折走；终答行在；摘要行仍在（pill 被折）。
    expect(find.byType(ImagesRowWidget), findsOneWidget);
    expect(find.text('这两张是海边。'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '可把上面第 2 张合并成相册『甲』 · r'),
        findsOneWidget);
  });
}/// #89 用：第一轮吐工具调用，第二轮等 [release] 才吐终帧。
/// 门 Completer 懒创建于 streamChat（真实运行 zone），complete 即真续延。
class _GateChannel implements AgentChannel {
  Completer<void>? _gate;
  var _calls = 0;

  void release() => (_gate ??= Completer<void>()).complete();

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    _calls++;
    if (_calls == 2) await (_gate ??= Completer<void>()).future;
    if (_calls == 1) {
      yield AgentStreamEvent(done: AgentCompletion(null, [
        AgentToolCall('c1', 'library_overview', '{}'),
      ]));
    } else {
      yield AgentStreamEvent(done: AgentCompletion('好', []));
    }
  }
}

/// Channel for testing ignored card reopen after text reply (device M1 sequence).
/// First call: yield propose_cleanup tool call -> creates ConfirmCard.
/// Second call: yield text-only reply (no tool call) -> text bubble, card stays ignored.
class _YieldProposalThenTextChannel implements AgentChannel {
  var _callCount = 0;
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    _callCount++;
    if (_callCount == 1) {
      // First call: yield propose_cleanup tool call
      yield AgentStreamEvent(done: AgentCompletion(null, [
        AgentToolCall('tc1', 'propose_cleanup', '{"photo_ids":["p0"],"reason":"重复"}'),
      ]));
      return;
    }
    // Second call: yield text-only reply (no tool call)
    yield AgentStreamEvent(done: AgentCompletion('好的，我不会再提这个清理了。', []));
  }

}
