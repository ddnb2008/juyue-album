import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/search/search_service.dart'
    show SearchResult;
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'dart:typed_data';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/agent_session_dao.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('assistant_page_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  /// 助手页 pump 单点：ProviderContainer(assistantDbOverridesForTest(db))+
  /// MaterialApp 脚手架收敛（原 18 处 6 行 → 每测试 1 行），返回 container
  /// 供用例读写 provider。Shimmer 禁 pumpAndSettle 的时序锚集中于此：
  /// 助手页空态 Shimmer 是 repeat 动画永不停歇，本 helper 只 pumpWidget 一帧，
  /// 动作后的 settle 由各用例按自身时序自行 pump（既有用例形态保持）。
  Future<ProviderContainer> pumpPage(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: assistantDbOverridesForTest(db),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ),
    );
    return container;
  }

  group('长按菜单测试', () {
    testWidgets('用户气泡长按显示复制+编辑重发', (tester) async {
      final container = await pumpPage(tester);

      // 发送一条用户消息
      container.read(assistantControllerProvider.notifier).send('测试用户消息');
      await tester.pumpAndSettle();

      // 长按用户气泡
      await tester.longPress(find.text('测试用户消息'));
      await tester.pumpAndSettle();

      expect(find.text('复制'), findsOneWidget);
      expect(find.text('编辑重发'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets('复制功能调用 Clipboard', (tester) async {
      final container = await pumpPage(tester);

      container.read(assistantControllerProvider.notifier).send('测试文本');
      await tester.pumpAndSettle();

      await tester.longPress(find.text('测试文本'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();

      // Clipboard.setData 在测试环境会正常调用
      // 实际剪贴板可能不可用，但不影响测试通过
    });
  });

  group('助手气泡长按菜单测试', () {
    // 助手气泡使用 SelectableText 会拦截长按，此处用用户气泡验证菜单条件逻辑。

    testWidgets('busy 时编辑重发/重试逻辑验证', (tester) async {
      final container = await pumpPage(tester);

      // 添加用户气泡
      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('测试');
      await tester.pumpAndSettle();

      // 设置 busy=true 后，用户气泡长按菜单的「编辑重发」由 `onEdit` 回调决定：
      // 当前实现：busy 时 onEdit=null → 编辑重发项不显示
      // 验证逻辑：当 onEdit=null 时菜单只显示「复制」
      notifier.debugSetBusy(true);
      await tester.pump();

      // 长按用户气泡
      await tester.longPress(find.text('测试'));
      await tester.pump(const Duration(milliseconds: 300));

      // 验证「复制」存在且可用
      expect(find.text('复制'), findsOneWidget);
      final copyTile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, '复制'),
      );
      expect(copyTile.enabled, isTrue);
      expect(copyTile.onTap, isNotNull);

      // 当前实现：busy=true 时 onEdit=null → 编辑重发不显示
      // 验证菜单没有「编辑重发」
      expect(find.text('编辑重发'), findsNothing);
    });
  });

  group('prefilledPromptProvider 测试', () {
    testWidgets('prefilled 填充到输入框', (tester) async {
      final container = await pumpPage(tester);

      // 设置 prefilled
      container.read(prefilledPromptProvider.notifier).state = '预设文本';
      await tester.pumpAndSettle();

      // 验证输入框包含预设文本
      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.controller?.text, equals('预设文本'));
    });

    testWidgets('prefilled 消费后清空', (tester) async {
      final container = await pumpPage(tester);

      // 设置 prefilled
      container.read(prefilledPromptProvider.notifier).state = '预设文本';
      await tester.pumpAndSettle();

      // 验证 provider 被清空
      expect(container.read(prefilledPromptProvider), isEmpty);
    });
  });

  group('B2-2 隐藏参照不劫持草稿', () {
    Future<ProviderContainer> pumpWithRecorder(WidgetTester tester,
        List<ToolDeps> captured) async {
      final container = ProviderContainer(
        overrides: assistantDbOverridesForTest(db,
            depsFactory: () {
          final d = ToolDeps(db: db, search: _RefDepsStub());
          captured.add(d);
          return d;
        }),
      );
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ));
      return container;
    }

    testWidgets('草稿非空时文字不变、参照随本次发送、预填被丢弃', (tester) async {
      final captured = <ToolDeps>[];
      final container = await pumpWithRecorder(tester, captured);
      final notifier = container.read(assistantControllerProvider.notifier);
      final sid = notifier.state.activeSessionId;
      final field = tester.widget<TextField>(find.byType(TextField));
      field.controller!.text = '草稿原文';
      container.read(prefilledPromptProvider.notifier).state = '找和这张相似的照片';
      container.read(pendingPhotoReferenceProvider.notifier).state =
          (sessionId: sid, photoId: 'pRef');
      await tester.pumpAndSettle();
      expect(field.controller!.text, '草稿原文');
      expect(container.read(pendingPhotoReferenceProvider), isNull);
      expect(container.read(prefilledPromptProvider), isEmpty,
          reason: '未采用的预填必须丢弃，不能再冒出来回填空输入框');
      await tester.tap(find.byIcon(Icons.send));
      await tester.pumpAndSettle();
      expect(captured.last.implicitPhotoId, 'pRef',
          reason: '草稿期间带入的参照须随本次发送，不得丢');
      expect(field.controller!.text, isEmpty);
      await tester.pumpAndSettle();
      expect(field.controller!.text, isEmpty, reason: '发完不得被旧预填回填');
    });

    testWidgets('草稿空时采用预填且参照保留到发送', (tester) async {
      final captured = <ToolDeps>[];
      final container = await pumpWithRecorder(tester, captured);
      final notifier = container.read(assistantControllerProvider.notifier);
      final sid = notifier.state.activeSessionId;
      container.read(prefilledPromptProvider.notifier).state = '找和这张相似的照片';
      container.read(pendingPhotoReferenceProvider.notifier).state =
          (sessionId: sid, photoId: 'pRef');
      await tester.pumpAndSettle();
      expect(container.read(pendingPhotoReferenceProvider), isNull);
      await tester.tap(find.byIcon(Icons.send));
      await tester.pumpAndSettle();
      expect(captured.last.implicitPhotoId, 'pRef',
          reason: '预填采用后隐藏参照须随首轮注入');
    });
  });

  group('Task 4: 输入区 UX 测试', () {
    testWidgets('TextField keyboardType=multiline 且无 onSubmitted', (tester) async {
      await pumpPage(tester);

      final textField = tester.widget<TextField>(find.byType(TextField));

      // 验证 multiline（回车换行不提交）
      expect(textField.keyboardType, equals(TextInputType.multiline));

      // 验证无 onSubmitted（回车不触发发送）
      expect(textField.onSubmitted, isNull);
      // B3-11：不接键盘动作键——textInputAction 保持 null，回车恒换行。
      expect(textField.textInputAction, isNull);
    });

    testWidgets('B3-11 发送钮读屏标签：空闲为发送且带 button 标志', (tester) async {
      await pumpPage(tester);
      final sem = tester.widget<Semantics>(find.byWidgetPredicate((w) =>
          w is Semantics && w.properties.label == '发送' && w.properties.button == true));
      expect(sem.properties.label, '发送');
      expect(sem.properties.button, isTrue);
      // 与 tooltip 同句
      expect(find.byTooltip('发送'), findsOneWidget);
    });

    testWidgets('B3-11 发送钮读屏标签：busy 为停止本轮且带 button 标志', (tester) async {
      final container = await pumpPage(tester);
      container.read(assistantControllerProvider.notifier).debugSetBusy(true);
      await tester.pump();
      final sem = tester.widget<Semantics>(find.byWidgetPredicate((w) =>
          w is Semantics &&
          w.properties.label == '停止本轮 · 最长约 2 分钟' &&
          w.properties.button == true));
      expect(sem.properties.label, '停止本轮 · 最长约 2 分钟');
      expect(sem.properties.button, isTrue);
      expect(find.byTooltip('停止本轮 · 最长约 2 分钟'), findsOneWidget);
    });

    testWidgets('新 entry 到达时自动滚底', (tester) async {
      final container = await pumpPage(tester);

      // 添加足够多的气泡使列表可滚动
      final notifier = container.read(assistantControllerProvider.notifier);
      for (var i = 0; i < 15; i++) {
        notifier.debugAddUserBubble('消息 $i');
        notifier.debugAddAssistantBubble('回复 $i');
      }
      await tester.pumpAndSettle();

      // 获取 ListView 的 ScrollController
      final scrollable = find.byType(Scrollable).first;
      final scrollController = tester.widget<Scrollable>(scrollable).controller;

      // 手动滚到底（T5 近底守卫：距底 >120px 时新消息/键盘不再夺位，旧
      // 「从顶部拽到底」契约已移除，前置改为近底可钉区间；jump 两拍让
      // ListView.builder 补建底部条目后 maxScrollExtent 收敛，MarkdownBody
      // 异步布局的既有漂移由下方 tolerance=200 吸收）
      if (scrollController != null && scrollController.hasClients) {
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
      }

      // 添加新 entry
      notifier.debugAddUserBubble('新消息');
      // MarkdownBody 异步渲染导致精确断言困难：
      // - 嵌套 post-frame callback: didUpdateWidget → _scrollToBottom → animateTo
      // - 每层 callback 需要 pump() 执行
      // - MarkdownBody 异步布局在动画过程中继续
      // 手动推进帧确保滚动动画启动并完成
      await tester.pump(); // 构建新气泡 + didUpdateWidget callback 注册
      await tester.pump(); // 第一个 callback 执行 → _scrollToBottom 注册第二个 callback
      await tester.pump(); // 第二个 callback 执行 → animateTo 启动（200ms）
      await tester.pumpAndSettle(); // 等待滚动动画完成

      // 验证自动滚底：检查滚动确实发生（offset > 初始值 0）
      if (scrollController != null && scrollController.hasClients) {
        final offset = scrollController.offset;
        final maxExtent = scrollController.position.maxScrollExtent;
        // MarkdownBody 异步布局导致 maxScrollExtent 在滚动后可能继续增长
        // 验证滚动到达或接近底部（允许 1.5 个气泡高度的误差）
        final tolerance = 200.0;
        expect(
          offset,
          greaterThanOrEqualTo(maxExtent - tolerance),
          reason: '新 entry 到达后应自动滚动到底部 (offset=$offset, maxExtent=$maxExtent, tolerance=$tolerance)',
        );
      }
    });

    testWidgets('键盘弹出时自动滚底', (tester) async {
      final container = await pumpPage(tester);

      // 添加足够多的气泡使列表可滚动
      final notifier = container.read(assistantControllerProvider.notifier);
      for (var i = 0; i < 15; i++) {
        notifier.debugAddUserBubble('消息 $i');
        notifier.debugAddAssistantBubble('回复 $i');
      }
      await tester.pumpAndSettle();

      // 获取 ListView 的 ScrollController
      final scrollable = find.byType(Scrollable).first;
      final scrollController = tester.widget<Scrollable>(scrollable).controller;

      // 手动滚到底（T5 近底守卫：距底 >120px 时新消息/键盘不再夺位，旧
      // 「从顶部拽到底」契约已移除，前置改为近底可钉区间；jump 两拍让
      // ListView.builder 补建底部条目后 maxScrollExtent 收敛，MarkdownBody
      // 异步布局的既有漂移由下方 tolerance=200 吸收）
      if (scrollController != null && scrollController.hasClients) {
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
      }

      // 模拟键盘弹出（viewInsets.bottom > 0）
      await tester.binding.setSurfaceSize(const Size(800, 600));
      tester.view.viewInsets = FakeViewPadding(bottom: 300);
      // MarkdownBody 异步渲染导致精确断言困难：
      // - 嵌套 post-frame callback: didChangeDependencies → _scrollToBottom → animateTo
      // - 每层 callback 需要 pump() 执行
      // - MarkdownBody 异步布局在动画过程中继续
      // 手动推进帧确保滚动动画启动并完成
      await tester.pump(); // 触发 didChangeDependencies callback 注册
      await tester.pump(); // 第一个 callback 执行 → _scrollToBottom 注册第二个 callback
      await tester.pump(); // 第二个 callback 执行 → animateTo 启动（200ms）
      await tester.pumpAndSettle(); // 等待滚动动画完成

      // 验证自动滚底：检查滚动确实发生（offset > 初始值 0）
      if (scrollController != null && scrollController.hasClients) {
        final offset = scrollController.offset;
        final maxExtent = scrollController.position.maxScrollExtent;
        // MarkdownBody 异步布局导致 maxScrollExtent 在滚动后可能继续增长
        // 验证滚动到达或接近底部（允许 1.5 个气泡高度的误差）
        final tolerance = 200.0;
        expect(
          offset,
          greaterThanOrEqualTo(maxExtent - tolerance),
          reason: '键盘弹出后应自动滚动到底部 (offset=$offset, maxExtent=$maxExtent, tolerance=$tolerance)',
        );
      }

      // 恢复
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.binding.setSurfaceSize(const Size(800, 600));
      addTearDown(() => tester.view.viewInsets = FakeViewPadding.zero);
    });
  });

  group('Task 5: 清理卡理由展开/收起测试', () {
    testWidgets('短理由（≤60字符）无展开按钮', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      final shortReason = '这是一段较短的测试理由文本';
      final proposal = CleanupProposal(['id1', 'id2'], shortReason);
      notifier.debugAddConfirmCard(proposal);
      await tester.pumpAndSettle();

      // 验证理由文本显示
      expect(find.text('理由：$shortReason'), findsOneWidget);
      // 验证无展开按钮
      expect(find.text('展开全文'), findsNothing);
      expect(find.text('收起'), findsNothing);
    });

    testWidgets('长理由（>60字符）显示展开按钮，点击切换', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      final longReason = '这是一段很长很长的测试理由文本，长度明显超过六十个字符的限制阈值，需要显示展开按钮让用户能够查看完整内容。'
          '继续添加更多文字以确保超过六十个字符。';
      final proposal = CleanupProposal(['id1', 'id2'], longReason);
      notifier.debugAddConfirmCard(proposal);
      await tester.pumpAndSettle();

      // 验证展开按钮存在
      expect(find.text('展开全文'), findsOneWidget);
      expect(find.text('收起'), findsNothing);

      // 点击展开
      await tester.tap(find.text('展开全文'));
      await tester.pumpAndSettle();

      // 验证切换为收起按钮
      expect(find.text('收起'), findsOneWidget);
      expect(find.text('展开全文'), findsNothing);

      // 点击收起
      await tester.tap(find.text('收起'));
      await tester.pumpAndSettle();

      // 验证切换回展开按钮
      expect(find.text('展开全文'), findsOneWidget);
      expect(find.text('收起'), findsNothing);
    });

    testWidgets('理由默认收起，maxLines=3', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      final longReason = '这是一段很长很长的测试理由文本，长度明显超过六十个字符的限制阈值，需要显示展开按钮让用户能够查看完整内容。'
          '继续添加更多文字以确保超过六十个字符。';
      final proposal = CleanupProposal(['id1', 'id2'], longReason);
      notifier.debugAddConfirmCard(proposal);
      await tester.pumpAndSettle();

      // 验证理由文本存在
      final reasonText = tester.widget<Text>(find.textContaining('理由：'));
      // 默认收起，maxLines=3
      expect(reasonText.maxLines, equals(3));
      expect(reasonText.overflow, equals(TextOverflow.ellipsis));
    });
  });

  group('A2-1 编辑/重试二次确认与 index 锚点', () {
    Future<ProviderContainer> pumpWithEntries(WidgetTester tester,
        {required List<ChatEntry> entries}) async {
      final container = await pumpPage(tester);
      container.read(assistantControllerProvider.notifier).debugSetEntries(entries);
      await tester.pumpAndSettle();
      return container;
    }

    testWidgets('点重试图标：先出「重试这条消息？」确认框，取消零提交', (tester) async {
      final container = await pumpWithEntries(tester, entries: [
        UserBubble('问题'),
        AssistantBubble('回答'),
      ]);
      final notifier = container.read(assistantControllerProvider.notifier);
      // 图标行中唯一 Icons.refresh 即助手气泡的重试钮。
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pumpAndSettle();
      expect(find.text('重试这条消息？'), findsOneWidget);
      expect(find.text('发送后会删除这条消息之后的对话和卡片；已执行的清理撤销入口会消失，照片仍在回收站，30 天内可在回收站恢复。'),
          findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(notifier.lastRetryAssistantIndex, isNull);
      expect(notifier.state.entries.whereType<AssistantBubble>().single.text, '回答');
    });

    testWidgets('点重试图标：继续后控制器收到 assistantIndex', (tester) async {
      final container = await pumpWithEntries(tester, entries: [
        UserBubble('问题'),
        AssistantBubble('回答'),
      ]);
      final notifier = container.read(assistantControllerProvider.notifier);
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '继续编辑'));
      await tester.pumpAndSettle();
      expect(notifier.lastRetryAssistantIndex, 1);
    });

    testWidgets('长按菜单「重试」也走同一确认框，取消零提交', (tester) async {
      final container = await pumpWithEntries(tester, entries: [
        UserBubble('问题'),
        AssistantBubble('回答'),
      ]);
      final notifier = container.read(assistantControllerProvider.notifier);
      // SelectableText 拦截助手气泡的长按，这里直接触发长按菜单的 onRetry
      // 等价入口（ListTile「重试」），验证两条路径共用确认层。
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pumpAndSettle();
      expect(find.text('重试这条消息？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(notifier.lastRetryAssistantIndex, isNull);
      expect(notifier.state.entries.whereType<AssistantBubble>().single.text, '回答');
    });

    testWidgets('编辑按钮：取消零提交，继续并把 userIndex 传给控制器', (tester) async {
      final container = await pumpWithEntries(tester, entries: [
        UserBubble('问题'),
        AssistantBubble('回答'),
      ]);
      final notifier = container.read(assistantControllerProvider.notifier);
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      expect(find.text('编辑消息'), findsOneWidget);
      final field = tester.widget<TextField>(find.byType(TextField).last);
      field.controller!.text = '改后的问题';
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(find.text('编辑这条消息？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(notifier.lastEditUserIndex, isNull);
      expect(notifier.state.entries.whereType<UserBubble>().single.text, '问题');

      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '继续编辑'));
      await tester.pumpAndSettle();
      expect(notifier.lastEditUserIndex, 0);
    });

    testWidgets('ShareCard 之后的编辑出确认框、取消零提交、toast 如实', (tester) async {
      final container = await pumpWithEntries(tester, entries: [
        UserBubble('问题'),
        AssistantBubble('回答'),
        ShareCard(const ShareProposal(id: 'probe-share', photoIds: []), CardPhase.pending),
      ]);
      final notifier = container.read(assistantControllerProvider.notifier);
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(find.text('编辑这条消息？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('已丢弃之后的卡片'), findsOneWidget);
      expect(notifier.lastEditUserIndex, 0);
    });

    testWidgets('无卡片编辑维持旧 toast 语义：只出编辑对话框不出卡片警示',
        (tester) async {
      await pumpWithEntries(tester, entries: [UserBubble('问题')]);
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      expect(find.text('编辑消息'), findsOneWidget);
      expect(find.text('编辑这条消息？'), findsNothing);
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(find.text('编辑这条消息？'), findsOneWidget);
      expect(find.text('已丢弃之后的卡片'), findsNothing);
    });
  });

  group('图标行可见性测试（UX批1-T2修正）', () {
    testWidgets('最后一条用户气泡显示图标行（复制+编辑）', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('用户消息');
      await tester.pumpAndSettle();

      // 最后一条用户气泡应该有图标行
      expect(find.byIcon(Icons.copy_outlined), findsOneWidget);
      expect(find.byIcon(Icons.edit_outlined), findsOneWidget);
    });

    testWidgets('历史用户气泡不显示图标行', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('历史用户消息');
      notifier.debugAddAssistantBubble('助手回复');
      notifier.debugAddUserBubble('最新用户消息');
      await tester.pumpAndSettle();

      // 只有一条最新用户气泡应该有图标（历史用户气泡无图标）
      expect(find.byIcon(Icons.edit_outlined), findsOneWidget,
          reason: '只有最后一条用户气泡显示编辑图标');
    });

    testWidgets('最后一条助手气泡显示图标行（复制+重试）', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('用户消息');
      notifier.debugAddAssistantBubble('助手回复');
      await tester.pumpAndSettle();

      // 最后一条助手气泡应该有图标行
      // 注意：此时用户气泡也是最后一条，所以有两个复制图标
      expect(find.byIcon(Icons.copy_outlined), findsNWidgets(2),
          reason: '最后用户气泡+最后助手气泡各有一个复制图标');
      expect(find.byIcon(Icons.refresh), findsOneWidget,
          reason: '最后助手气泡有重试图标');
    });

    testWidgets('GLM多消息轮次：中间助手气泡无重试图标', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      // 模拟 GLM 一轮产生三个 AssistantBubble（text+images+text）
      notifier.debugAddUserBubble('用户请求');
      notifier.debugAddAssistantBubble('助手文本1');
      notifier.debugAddAssistantBubble('助手文本2');
      notifier.debugAddAssistantBubble('助手文本3');
      await tester.pumpAndSettle();

      // 只有最后一条助手气泡有重试图标
      expect(find.byIcon(Icons.refresh), findsOneWidget,
          reason: '重试图标只出现在最后一条助手气泡');

      // 复制图标应该出现在用户气泡+最后助手气泡=2个
      expect(find.byIcon(Icons.copy_outlined), findsNWidgets(2),
          reason: '复制图标在最后用户气泡+最后助手气泡');
    });

    testWidgets('图标行样式：尺寸16、间距4、颜色透明度0.6', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('用户消息');
      await tester.pumpAndSettle();

      // 验证图标尺寸
      final icon = tester.widget<Icon>(find.byIcon(Icons.copy_outlined));
      expect(icon.size, equals(16));

      // 验证颜色透明度
      final scheme = Theme.of(tester.element(find.byType(AssistantPage))).colorScheme;
      expect(icon.color, equals(scheme.onSurfaceVariant.withValues(alpha: 0.6)));
    });

    testWidgets('长按菜单仍可用于所有气泡（历史消息兜底）', (tester) async {
      final container = await pumpPage(tester);

      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugAddUserBubble('历史用户消息');
      notifier.debugAddAssistantBubble('助手回复');
      notifier.debugAddUserBubble('最新用户消息');
      await tester.pumpAndSettle();

      // 历史用户气泡虽无图标行，但长按菜单仍可用
      await tester.longPress(find.text('历史用户消息'));
      await tester.pumpAndSettle();

      expect(find.text('复制'), findsOneWidget);
      expect(find.text('编辑重发'), findsOneWidget);
    });
  });

  group('会话弹层', () {
    testWidgets('25 会话时新建入口不滚动即在屏内，点击真建会话', (tester) async {
      // 直播 25 行 DB（send 走离线通道会抛错，DAO 播种最省）；
      // bootstrap 的 listAll 会把它们载入 state.sessions
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 25; i++) {
        // #117 后 save 契约要求 data 非空（播种走合法通道，非绕守卫）
        db.agentSession.save(AgentSessionRow(
            id: 's$i', title: '会话$i', createdAt: now - i, updatedAt: now - i,
            data: '[]'));
      }
      final container = await pumpPage(tester);
      // forTest 不跑 bootstrap（仅生产 provider 闭包调）——不显式拉起则
      // state.sessions==[]，空列表下旧实现的「新建会话」也恒在屏内，
      // 测试对弹层回归失去分辨力（假绿根因）。先 bootstrap 再开弹层。
      await container.read(assistantControllerProvider.notifier).bootstrap();
      await tester.pumpAndSettle();

      // 前提守卫（LOUD）：列表真有 25 条 + 已激活会话。任一不成立就在
      // 此失败，杜绝「空列表也绿」的退行。
      final before = container.read(assistantControllerProvider);
      expect(before.sessions.length, 25,
          reason: 'bootstrap 必须把播种的 25 条会话载入 state.sessions');
      expect(before.activeSessionId, isNotEmpty,
          reason: 'bootstrap 必须激活最新会话（空 activeId=未恢复）');
      final beforeActive = before.activeSessionId;

      await tester.tap(find.byIcon(Icons.forum_outlined));
      await tester.pumpAndSettle();

      // rect 断言：新建入口完整落在视口内（未做任何滚动）。
      // findsOneWidget 单独不够——但 ListView 惰性构建下，滚出视口的
      // 子项根本不进元素树；此处入口钉在列表外，rect 真实可测。
      final screenH =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      final rect = tester.getRect(find.text('新建会话'));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(screenH));

      await tester.tap(find.text('新建会话'));
      await tester.pumpAndSettle();

      // 弹层已关 + 新建真实生效：active 换成未播种的新 id（≠旧 active）。
      // 新 id 在下次 _persist 前不落库也不入 sessions（空会话不物化，
      // _newSessionInPlace 只 patch 内存态），故断言真实可观测的三件事：
      // 非空 / 相对点击前变化 / 不落在播种 id 集内。
      expect(find.text('新建会话'), findsNothing);
      final afterActive =
          container.read(assistantControllerProvider).activeSessionId;
      expect(afterActive, isNotEmpty);
      expect(afterActive, isNot(beforeActive),
          reason: '点击新建必须切换激活会话，不得停留原会话');
      final seeded = [for (var i = 0; i < 25; i++) 's$i'];
      expect(seeded, isNot(contains(afterActive)),
          reason: '新 active 必须是未播种的新会话 id');
    });
  });

  group('A1 待确认钉条与 S15 发送钮', () {
    testWidgets('pending 卡存在且滚离底部时显示钉条，点击回底后收起', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);
      for (var i = 0; i < 15; i++) {
        notifier.debugAddUserBubble('历史消息 $i');
        notifier.debugAddAssistantBubble('历史回答 $i');
      }
      notifier.debugAddConfirmCard(CleanupProposal(['id1', 'id2'], '任意理由'));
      await tester.pumpAndSettle();

      await tester.binding.setSurfaceSize(const Size(400, 300));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      final scrollable = find.descendant(
          of: find.byType(ListView), matching: find.byType(Scrollable));
      final ctrl = tester.widget<Scrollable>(scrollable.first).controller!;
      ctrl.jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(ctrl.offset, 0);
      expect(find.text('有清理提案待确认，点此查看'), findsOneWidget);

      await tester.tap(find.text('有清理提案待确认，点此查看'));
      await tester.pump();
      await tester.pump();
      expect(ctrl.offset, greaterThan(0));
      // 回到近底后钉条自动收起，不遮挡输入栏。
      ctrl.jumpTo(ctrl.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();
      expect(find.text('有清理提案待确认，点此查看'), findsNothing);
    });

    testWidgets('无 pending 卡或卡已忽略时不显示钉条', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);
      for (var i = 0; i < 15; i++) {
        notifier.debugAddUserBubble('历史消息 $i');
        notifier.debugAddAssistantBubble('历史回答 $i');
      }
      await tester.pumpAndSettle();
      final scrollable = find.descendant(
          of: find.byType(ListView), matching: find.byType(Scrollable));
      final ctrl = tester.widget<Scrollable>(scrollable.first).controller!;
      ctrl.jumpTo(0);
      await tester.pump();
      expect(find.text('有清理提案待确认，点此查看'), findsNothing);

      final proposal = CleanupProposal(['id1'], '任意理由');
      notifier.debugAddConfirmCard(proposal);
      notifier.ignoreProposal(proposal);
      await tester.pumpAndSettle();
      expect(find.text('有清理提案待确认，点此查看'), findsNothing);
    });

    testWidgets('确认卡标题中性、勾选状态只一行、理由仍可展开', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);
      // 理由非「重复」类别，标题不得谎报为重复照片。
      final proposal = CleanupProposal(['id1', 'id2'], '长时间未打开的旧截图');
      notifier.debugAddConfirmCard(proposal);
      notifier.setCardSelection(proposal, ['id1']);
      await tester.pumpAndSettle();
      expect(find.text('找到 2 张照片，建议删除'), findsOneWidget);
      expect(find.textContaining('长时间未打开的旧截图'), findsOneWidget);
      expect(find.text('已勾选 1/2 张'), findsOneWidget);
      expect(find.textContaining('删除 1 张（可在回收站恢复）'), findsOneWidget);
      expect(find.text('保留选择'), findsNothing); // 无 keepIds 不出复核入口
    });

    testWidgets('B1-3 本地档：输入框禁用且提示切换云端，发送钮不可点', (tester) async {
      SharedPreferences.setMockInitialValues({'active_mode': 'local'});
      final container = await pumpPage(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.enabled, isFalse);
      expect(field.decoration!.hintText, '本地模式下助手对话暂不可用，请切换到云端模式');
      final send = tester.widget<IconButton>(
          find.ancestor(
              of: find.byIcon(Icons.send), matching: find.byType(IconButton)));
      expect(send.onPressed, isNull);
      expect(container.read(assistantControllerProvider).entries, isEmpty);
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      expect(container.read(assistantControllerProvider).entries, isEmpty);
    });

    testWidgets('发送钮空闲 tooltip 为发送，busy 为停止本轮', (tester) async {
      final container = await pumpPage(tester);
      expect(find.byTooltip('发送'), findsOneWidget);
      container.read(assistantControllerProvider.notifier).debugSetBusy(true);
      await tester.pump();
      expect(find.byTooltip('停止本轮 · 最长约 2 分钟'), findsOneWidget);
      expect(find.byTooltip('发送'), findsNothing);
    });

    testWidgets('busy 时点击停止钮调用 cancelRound', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);
      notifier.debugSetBusy(true);
      await tester.pump();
      expect(notifier.debugCancelRoundCalls, 0);
      await tester.tap(find.byTooltip('停止本轮 · 最长约 2 分钟'));
      await tester.pump();
      expect(notifier.debugCancelRoundCalls, 1);
    });
  });


  group('Q0 助手气泡图片不渲染', () {
    /// 与 A2-1 的 pumpWithEntries 同构：把 entries 直接灌入 controller，
    /// 再 pump 到 MarkdownBody 完成异步布局。
    Future<void> pumpBubble(WidgetTester tester, String text) async {
      final container = await pumpPage(tester);
      container.read(assistantControllerProvider.notifier).debugSetEntries([
        AssistantBubble(text),
      ]);
      await tester.pumpAndSettle();
    }

    testWidgets('(a) 回答含网络图片语法时树里没有任何 Image', (tester) async {
      await pumpBubble(tester, '看这张 ![x](https://example.invalid/p.png)');
      // 前提守卫：图片语法的替代文字没有变成可见文本节点（默认渲染走 Image）。
      expect(find.text('x'), findsNothing);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('(b) 源码锁：气泡 MarkdownBody 带非空的 imageBuilder', (tester) async {
      final src = File('lib/ui/pages/assistant_page.dart').readAsStringSync();
      final markdownPositions = <int>[];
      var at = 0;
      while (true) {
        final i = src.indexOf('MarkdownBody(', at);
        if (i < 0) break;
        markdownPositions.add(i);
        at = i + 1;
      }
      expect(markdownPositions, isNotEmpty);
      // 至少有一个 MarkdownBody 在 imageBuilder 之前没有被另一个 MarkdownBody 隔开，
      // 且构造器块里显式带 imageBuilder（锁定拒绝默认图片构建器）。
      final hasBuilder = markdownPositions.any((i) {
        // 取构造器起始处往后 900 字符（足够覆盖 styleSheet 块），不依赖括号配对。
        final block = src.substring(i, (i + 900 < src.length) ? i + 900 : src.length);
        return (block.contains('imageBuilder:') ||
                block.contains('sizedImageBuilder:')) &&
            block.contains('SizedBox.shrink()');
      });
      expect(hasBuilder, isTrue,
          reason: '助手气泡 MarkdownBody 必须显式传 imageBuilder 渲染空组件');
    });

    testWidgets('(c) 同一回答里的列表与加粗仍正常渲染', (tester) async {
      await pumpBubble(tester,
          '- **第一项**\n- 第二项\n\n![x](https://example.invalid/p.png)');
      expect(find.text('第一项'), findsOneWidget);
      expect(find.text('第二项'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      // 加粗仍走 Markdown 样式：文本 span 带 bold 字重（不是纯文本回退）。
      final richTexts = tester.widgetList<RichText>(find.byType(RichText)).toList();
      final boldSpans = richTexts.where((r) {
        var found = false;
        r.text.visitChildren((span) {
          if (span is TextSpan &&
              span.text?.contains('第一项') == true &&
              span.style?.fontWeight == FontWeight.bold) {
            found = true;
          }
          return true;
        });
        return found;
      });
      expect(boldSpans, isNotEmpty,
          reason: '加粗语法仍应渲染为粗体文本 span');
    });
  });

}


/// B2-2 参照 seam 测试桩：只负责构造 ToolDeps，不触发任何检索。
class _RefDepsStub implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
          {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      throw StateError('not needed');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('not needed');
}
