/// T5 stage1 三小修回归锁（2026-11-15 scanbar-ux 批）：
/// ① 助手气泡 MarkdownBody selectable:false（复制走图标行/长按菜单，
///    SelectableText 拦截长按的已知取舍退役）；
/// ② _scrollToBottom 近底守卫：回看历史（距底 >120px）新消息不夺滚动位，
///    近底改 jumpTo 即时钉底（无动画尾随）；
/// ③ ImagesRow 消费点套 vertical:8 Padding（图行与上下文呼吸感）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('assistant_t5_stage1');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<ProviderContainer> pumpPage(WidgetTester tester,
      {List<ChatEntry>? entries}) async {
    final container = ProviderContainer(
      overrides: assistantDbOverridesForTest(db),
    );
    if (entries != null) {
      container.read(assistantControllerProvider.notifier).state =
          AssistantState(entries: entries);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ),
    );
    return container;
  }

  group('T5-5c 气泡不可选中', () {
    testWidgets('助手气泡在屏时页面零 SelectableText', (tester) async {
      await pumpPage(tester,
          entries: [AssistantBubble('助手回复正文，含设备型号等长文本。')]);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('助手回复正文，含设备型号等长文本。'), findsOneWidget);
      // selectable:false 契约锁：flutter_markdown 的 selectable 走
      // SelectableText 渲染，关掉后全页不得再出现该类型。
      expect(find.byType(SelectableText), findsNothing);
    });
  });

  group('T5-5b 近底守卫', () {
    testWidgets('回看历史（距底 >120px）时新消息不夺走滚动位', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);

      // 灌满列表（远超一屏）。近底守卫下，列表填充不会从顶部自动钉底，
      // 滚动位一律显式驱动。
      for (var i = 0; i < 40; i++) {
        notifier.debugAddUserBubble('历史消息 $i');
      }
      await tester.pump();
      await tester.pump();

      final scrollable = tester.state<ScrollableState>(
          find.descendant(
              of: find.byType(ListView), matching: find.byType(Scrollable)));
      expect(scrollable.position.maxScrollExtent, greaterThan(200),
          reason: '前置：列表须可滚，测试才有意义');

      // 拖回顶部（距底远超 120）
      await tester.drag(find.byType(ListView), const Offset(0, 2000));
      await tester.pump();
      expect(scrollable.position.pixels, 0);

      // 新消息到达 → 守卫生效，滚动位不动
      notifier.debugAddUserBubble('新消息');
      await tester.pump();
      await tester.pump();
      expect(scrollable.position.pixels, 0,
          reason: '用户回看历史时新消息不得把列表拽到底');
    });

    testWidgets('近底（距底 <120px）时新消息即时钉底、无动画尾随', (tester) async {
      final container = await pumpPage(tester);
      final notifier = container.read(assistantControllerProvider.notifier);

      for (var i = 0; i < 40; i++) {
        notifier.debugAddUserBubble('历史消息 $i');
      }
      await tester.pump();
      await tester.pump();

      final scrollable = tester.state<ScrollableState>(
          find.descendant(
              of: find.byType(ListView), matching: find.byType(Scrollable)));
      final max = scrollable.position.maxScrollExtent;

      // 停在距底 10px 处（守卫阈值 120 以内；滚动位显式驱动）
      scrollable.position.jumpTo(max - 10);
      notifier.debugAddUserBubble('新消息');
      // 只 pump 一帧：jumpTo 即时生效；若回归 animateTo，
      // 动画第一帧后 pixels 必小于新 max，断言即红。
      await tester.pump();
      await tester.pump();
      expect(scrollable.position.pixels, scrollable.position.maxScrollExtent);
    });
  });

  group('T5-5a ImagesRow 纵向间距', () {
    testWidgets('ImagesRowWidget 外层 Padding 为 vertical:8', (tester) async {
      db.photoMeta.upsert(PhotoMeta(
        id: 't5_p1',
        path: '/test/p1.jpg',
        sha256: 't5_sha_1',
        modality: MediaModality.photo,
        thumbPath: 't5_thumb_1.jpg',
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 't5_p2',
        path: '/test/p2.jpg',
        sha256: 't5_sha_2',
        modality: MediaModality.photo,
        thumbPath: 't5_thumb_2.jpg',
      ));

      await pumpPage(tester, entries: [ImagesRow(['t5_p1', 't5_p2'])]);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(ImagesRowWidget), findsOneWidget);
      final padding = tester.widget<Padding>(
        find
            .ancestor(
                of: find.byType(ImagesRowWidget),
                matching: find.byType(Padding))
            .first,
      );
      expect(padding.padding, const EdgeInsets.symmetric(vertical: 8));
    });
  });
}
