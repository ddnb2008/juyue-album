/// X1：一轮结束后自动滚到最终回答，除非用户本轮已上滑回看。
/// 四例分别锁住：无手势时轮末强制落底、本轮触摸上滑后轮末不夺位、
/// 嵌套缩略图横滑不算上滑、同帧开关一轮不抛异常也不动滚动位。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('round_end_scroll_test');
    db = AppDatabase.openAt(
      File('${tmp.path}${Platform.pathSeparator}album.db'),
    );
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<(ProviderContainer, ScrollController)> pumpPage(
    WidgetTester tester,
    List<ChatEntry> entries,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(
      overrides: assistantDbOverridesForTest(db),
    );
    addTearDown(container.dispose);
    container.read(assistantControllerProvider.notifier).state = AssistantState(
      entries: entries,
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: AssistantPage())),
      ),
    );
    await tester.pumpAndSettle();
    final ctrl = tester
        .widget<Scrollable>(find.byType(Scrollable).first)
        .controller!;
    return (container, ctrl);
  }

  List<ChatEntry> longSession() => [
    for (var i = 0; i < 30; i++) UserBubble('历史问题 $i'),
  ];

  testWidgets('(a) 轮末最终回答落在折叠线下且用户未上滑：强制落到真实末尾', (tester) async {
    final (container, ctrl) = await pumpPage(tester, longSession());
    final notifier = container.read(assistantControllerProvider.notifier);
    expect(ctrl.position.maxScrollExtent, greaterThan(200));

    notifier.debugSetBusy(true);
    await tester.pumpAndSettle();
    ctrl.jumpTo(0);
    await tester.pumpAndSettle();
    notifier.debugAddAssistantBubble('本轮最终回答');
    await tester.pumpAndSettle();
    expect(
      ctrl.position.maxScrollExtent - ctrl.offset,
      greaterThan(120),
      reason: '前置：终答须在近底守卫之外',
    );

    notifier.debugSetBusy(false);
    await tester.pumpAndSettle();
    expect(
      ctrl.position.maxScrollExtent - ctrl.offset,
      lessThanOrEqualTo(120),
      reason: '轮末须把终答带入近底区',
    );
  });

  testWidgets('(b) 本轮触摸上滑回看后轮末不夺位：位置留在拖拽落点', (tester) async {
    final (container, ctrl) = await pumpPage(tester, longSession());
    final notifier = container.read(assistantControllerProvider.notifier);

    notifier.debugSetBusy(true);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).first, const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(ctrl.offset, 0, reason: '触摸上滑落点须远离底部');
    notifier.debugAddAssistantBubble('本轮最终回答');
    await tester.pumpAndSettle();

    notifier.debugSetBusy(false);
    await tester.pumpAndSettle();
    expect(ctrl.offset, lessThanOrEqualTo(1), reason: '用户已上滑，轮末不得拽回底部');
    expect(ctrl.position.maxScrollExtent - ctrl.offset, greaterThan(120));
  });

  testWidgets('(c) 嵌套缩略图横滑不算上滑：轮末仍强制落底', (tester) async {
    final entries = <ChatEntry>[
      ImagesRow([for (var i = 0; i < 10; i++) 'p$i']),
      ...longSession(),
    ];
    final (container, ctrl) = await pumpPage(tester, entries);
    final notifier = container.read(assistantControllerProvider.notifier);

    notifier.debugSetBusy(true);
    await tester.pumpAndSettle();
    ctrl.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.byType(ImagesRowWidget), findsOneWidget);
    await tester.drag(find.byType(ImagesRowWidget), const Offset(-200, 0));
    await tester.pumpAndSettle();
    notifier.debugAddAssistantBubble('本轮最终回答');
    await tester.pumpAndSettle();
    expect(
      ctrl.position.maxScrollExtent - ctrl.offset,
      greaterThan(120),
      reason: '前置：终答仍须在守卫之外',
    );

    notifier.debugSetBusy(false);
    await tester.pumpAndSettle();
    expect(
      ctrl.position.maxScrollExtent - ctrl.offset,
      lessThanOrEqualTo(120),
      reason: '缩略图横滑不算用户上滑聊天列表',
    );
  });

  testWidgets('(d) 同帧开始又结束的一轮：不抛异常，滚动位不变', (tester) async {
    final (container, ctrl) = await pumpPage(tester, [
      UserBubble('短问'),
      AssistantBubble('短答'),
    ]);
    final notifier = container.read(assistantControllerProvider.notifier);
    final before = ctrl.offset;
    expect(ctrl.position.maxScrollExtent, 0, reason: '短会话不可滚');

    notifier.debugSetBusy(true);
    notifier.debugSetBusy(false);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(ctrl.offset, before);
  });
}
