/// A1-2b：中断披露行在会话重开/切回时必须落屏。
/// 长会话的真实设备证据：披露行存在 blob 末尾，但列表打开时停在远离末尾
/// 的位置，小字始终在折叠线之下。本套测试锁住会话身份变化沿的强制滚底，
/// 同时锁住普通会话与 T5 近底守卫零回归。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/agent_session_dao.dart' show AgentSessionRow;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/agent/agent_loop.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart'
    show AssistantPage, assistantDbOverridesForTest, hasTrailingInterruptedNote;
import '../../agent/scripted_agent_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('a12b_reopen_scroll_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Map<String, Object?> user(String t) => {'t': 'u', 'text': t};

  /// 播种长会话：20 个历史轮把披露行顶到折叠线之外；尾部带审计行。
  /// [finalNote]=本轮中断/停止收尾写入的终态说明（替代恢复小字）。
  void seedSession(String id, {required bool withNote, bool finalNote = false}) {
    final entries = <Map<String, Object?>>[
      for (var i = 0; i < 24; i++) user('历史问题 $i'),
      user('上一轮的最后问题'),
      if (withNote || finalNote) ...[
        {'t': 'sys', 'text': finalNote ? kInterruptedFinalNote : kRecoveredInterruptedNote},
        {'t': 'sys', 'text': '工具执行：整理相册 成功'},
      ],
    ];
    db.agentSession.save(AgentSessionRow(
      id: id,
      title: '长会话',
      createdAt: 1000,
      updatedAt: 2000,
      data: jsonEncode({'v': 1, 'entries': entries, 'history': <Object?>[]}),
    ));
  }

  /// 小视口 + 真实页面 + 真实 provider bootstrap；返回容器与滚动控制器。
  Future<(ProviderContainer, ScrollController)> pumpPage(
      WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(
        overrides: assistantDbOverridesForTest(db));
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    // provider 的 bootstrap 是 fire-and-forget；测试中显式 await 同一
    // controller 的 bootstrap，再推进帧让会话身份变化沿排的强制滚底落地。
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpAndSettle();
    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    return (container, ctrl);
  }

  bool onScreen(WidgetTester tester, String text) {
    final matches = find.textContaining(text, findRichText: true);
    if (matches.evaluate().isEmpty) return false;
    return matches.hitTestable().evaluate().isNotEmpty;
  }

  testWidgets('(a) 重开带中断披露的长会话：无滚动手势，披露小字与审计行落屏',
      (tester) async {
    seedSession('seed-a', withNote: true);
    final (_, ctrl) = await pumpPage(tester);
    expect(ctrl.offset, greaterThan(0), reason: '长会话应停在末尾而非顶部');
    // MarkdownBody 异步布局使 maxScrollExtent 继续增长；与既有滚底用例
    // 同口径的 200px 容差足以证明停在末尾区（视口 300px）。
    expect(ctrl.offset,
        greaterThanOrEqualTo(ctrl.position.maxScrollExtent - 200));
    expect(onScreen(tester, kRecoveredInterruptedNote), isTrue);
    expect(onScreen(tester, '工具执行：整理相册 成功'), isTrue);
  });

  testWidgets('(b) 同样长度的普通会话：仍停在顶部，首问落屏、末问不在屏上',
      (tester) async {
    seedSession('seed-b', withNote: false);
    final (_, ctrl) = await pumpPage(tester);

    expect(ctrl.offset, 0);
    expect(onScreen(tester, '历史问题 0'), isTrue);
    expect(onScreen(tester, '上一轮的最后问题'), isFalse);
  });

  testWidgets('(c) 从另一会话切回带中断披露的长会话：披露小字落屏', (tester) async {
    seedSession('seed-c', withNote: true);
    final (container, _) = await pumpPage(tester);

    // 不复用上一会话的滚动位：切到空会话再切回。
    container.read(assistantControllerProvider.notifier).newSession();
    await tester.pumpAndSettle();
    container.read(assistantControllerProvider.notifier).switchSession('seed-c');
    await tester.pumpAndSettle();

    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    expect(ctrl.offset, greaterThan(0));
    expect(onScreen(tester, kRecoveredInterruptedNote), isTrue);
  });

  testWidgets('(d) 滚离底部 >120px 后来新消息：不夺走滚动位（T5 守卫原样）',
      (tester) async {
    seedSession('seed-d', withNote: false);
    final (container, ctrl) = await pumpPage(tester);
    final notifier = container.read(assistantControllerProvider.notifier);
    for (var i = 0; i < 5; i++) {
      notifier.debugAddUserBubble('新增问题 $i');
      notifier.debugAddAssistantBubble('新增回复 $i');
    }
    await tester.pumpAndSettle();

    ctrl.jumpTo(0);
    await tester.pumpAndSettle();
    final before = ctrl.offset;
    expect(before, 0);

    notifier.debugAddUserBubble('不夺位的新消息');
    await tester.pumpAndSettle();

    // 嵌套 post-frame 在 pumpAndSettle 里已全部执行；守卫使 offset 不变。
    expect(ctrl.offset, before);
    expect(find.text('不夺位的新消息'), findsNothing);
  });

  test('(e) 纯尾部检查：末条用户气泡之后有披露为真；之后又有提问为假；无提问为假', () {
    final note = SystemNoteEntry(kRecoveredInterruptedNote);
    expect(
        hasTrailingInterruptedNote([
          UserBubble('旧问'),
          AssistantBubble('旧答'),
          UserBubble('最后问'),
          note,
          SystemNoteEntry('工具执行：整理相册 成功'),
        ]),
        isTrue);
    expect(
        hasTrailingInterruptedNote([
          UserBubble('旧问'),
          note,
          UserBubble('新问'),
        ]),
        isFalse);
    expect(hasTrailingInterruptedNote([note, AssistantBubble('无主小字')]),
        isFalse);
    // 中断轮终态说明与恢复小字同属中断披露。
    expect(
        hasTrailingInterruptedNote([
          UserBubble('问'),
          SystemNoteEntry(kInterruptedFinalNote),
        ]),
        isTrue);
  });

  testWidgets('(f) 停在上面的长会话里发话：列表立刻落到末尾', (tester) async {
    seedSession('seed-f', withNote: false);
    // 用可控事件流把本轮悬在 busy=true，确保发话沿被一帧真实构建观察到：
    // 默认离线通道 <1ms 失败时同一帧内 busy 真→假，页面根本看不到沿。
    final events = StreamController<AgentLoopEvent>();
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(db,
              ScriptedAgentChannel(batches: const []),
              debugLoopEvents: events.stream)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpAndSettle();
    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    expect(ctrl.offset, 0, reason: '普通长会话首屏停在顶部');

    final round = container.read(assistantControllerProvider.notifier).send('第二轮提问');
    await tester.pumpAndSettle();
    expect(ctrl.offset, greaterThan(0));
    expect(ctrl.offset, greaterThanOrEqualTo(ctrl.position.maxScrollExtent - 200));
    events.add(LoopDone(const []));
    await events.close();
    await round;
    await tester.pumpAndSettle();
  });

  testWidgets('(i) 强制落底后流式条目继续跟随：离真实末尾不超过 120px',
      (tester) async {
    seedSession('seed-i', withNote: false);
    // 同 (f)：可控事件流把本轮悬在 busy=true，让发话沿被一帧真实构建观察到。
    final events = StreamController<AgentLoopEvent>();
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(db,
              ScriptedAgentChannel(batches: const []),
              debugLoopEvents: events.stream)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpAndSettle();
    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    expect(ctrl.offset, 0, reason: '普通长会话首屏停在顶部');

    final notifier = container.read(assistantControllerProvider.notifier);
    final round = notifier.send('问');
    await tester.pumpAndSettle();
    expect(ctrl.offset, greaterThan(0));
    expect(ctrl.offset,
        greaterThanOrEqualTo(ctrl.position.maxScrollExtent - 120),
        reason: '强制落底须收敛到真实末尾的近底区');

    notifier.debugAddAssistantBubble('流式新条目');
    await tester.pumpAndSettle();
    expect(ctrl.offset,
        greaterThanOrEqualTo(ctrl.position.maxScrollExtent - 120),
        reason: '近底区内流式新条目须继续跟随');
    expect(onScreen(tester, '流式新条目'), isTrue);

    events.add(LoopDone(const []));
    await events.close();
    await round;
    await tester.pumpAndSettle();
  });

  testWidgets('(f2) 一轮在同一帧内开始又结束：仍然落到底', (tester) async {
    seedSession('seed-f2', withNote: false);
    // 默认离线 channel 让本轮在发话的同一帧内失败收尾（busy 真→假无构建
    // 观察），但发话沿按每次状态变更触发，仍须把列表带到末尾。
    final (container, ctrl) = await pumpPage(tester);
    expect(ctrl.offset, 0, reason: '普通长会话首屏停在顶部');

    await container.read(assistantControllerProvider.notifier).send('问');
    await tester.pumpAndSettle();

    expect(ctrl.offset, greaterThan(0));
    // S2c：强制落底隔帧再跳到长度收敛，因此真实末尾不再比落点低约 232px；
    // 120px 近底区 + 下方 onScreen 断言共同证明已落在真实末尾区。
    expect(ctrl.offset,
        greaterThanOrEqualTo(ctrl.position.maxScrollExtent - 120));
    expect(onScreen(tester, '问'), isTrue);
  });

  testWidgets('(g) 切回尾带「本轮已中断」的会话：中断小字落屏', (tester) async {
    seedSession('seed-g', withNote: false, finalNote: true);
    final (container, _) = await pumpPage(tester);
    final scrollAtOpen = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    expect(scrollAtOpen.offset, greaterThan(0));
    expect(onScreen(tester, kInterruptedFinalNote), isTrue);

    container.read(assistantControllerProvider.notifier).newSession();
    await tester.pumpAndSettle();
    container.read(assistantControllerProvider.notifier).switchSession('seed-g');
    await tester.pumpAndSettle();
    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    expect(ctrl.offset, greaterThan(0));
    expect(onScreen(tester, kInterruptedFinalNote), isTrue);
  });

  testWidgets('(h) 轮末不夺位：流式期间上滑后本轮结束，位置不变', (tester) async {
    final events = StreamController<AgentLoopEvent>();
    seedSession('seed-h', withNote: false);
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(overrides: [
      ...assistantDbOverridesForTest(db),
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(db,
              ScriptedAgentChannel(batches: const []),
              debugLoopEvents: events.stream)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: AssistantPage())),
    ));
    await container.read(assistantControllerProvider.notifier).bootstrap();
    await tester.pumpAndSettle();
    final ctrl = tester.widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;

    final notifier = container.read(assistantControllerProvider.notifier);
    final round = notifier.send('本轮提问');
    await tester.pump();
    await tester.pumpAndSettle();
    expect(ctrl.offset, greaterThan(0), reason: '发话沿已强制滚到底');

    // X1：改为真实触摸拖拽——新语义只认手势上滑为「用户回看」，
    // 程序 jumpTo 不算（断言「上滑后轮末不夺位」的意图不变）。
    await tester.drag(find.byType(ListView).first, const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(ctrl.offset, 0);

    notifier.debugAddAssistantBubble('流式中的新条目');
    await tester.pumpAndSettle();
    expect(ctrl.offset, 0, reason: '流式上滑后新条目不夺位');

    events.add(LoopDone(const [], interrupted: true));
    await events.close();
    await round;
    await tester.pumpAndSettle();
    expect(container.read(assistantControllerProvider).busy, isFalse);
    expect(ctrl.offset, 0, reason: '轮末也不夺位（T5 近底守卫）');
    expect(onScreen(tester, kInterruptedFinalNote), isFalse);
  });
}
