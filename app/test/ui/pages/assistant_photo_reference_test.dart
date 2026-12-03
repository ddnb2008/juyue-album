import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/features/search/search_service.dart'
    show SearchResult;
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/ui/pages/assistant_page.dart';

/// F1：照片参照「按到达取用」回归。驱动真实输入栏，断言每轮控制器边界
/// （wire 上是否带参照照片的事实行）；只读 id 值，不记文本/库内容。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late List<List<WireMessage>> calls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('assistant_photo_ref_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    calls = <List<WireMessage>>[];
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<ProviderContainer> pumpBar(WidgetTester tester) async {
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(db, _RecorderChannel(calls),
              depsFactory: () => ToolDeps(db: db, search: _RefStub()))),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AssistantPage()),
    ));
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> deliver(WidgetTester tester, ProviderContainer container,
      String sid, String pid, {String prefill = '找和这张相似的照片'}) async {
    container.read(prefilledPromptProvider.notifier).state = prefill;
    container.read(pendingPhotoReferenceProvider.notifier).state =
        (sessionId: sid, photoId: pid);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> sendText(WidgetTester tester, ProviderContainer container,
      String text) async {
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = text;
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    container.read(assistantControllerProvider.notifier).debugSetBusy(false);
    await tester.pump();
  }

  /// 每轮 wire 携带的参照 id；参照事实只经 sendWithPhotoReference 进入。
  List<String?> refsOf() => [
        for (final call in calls)
          RegExp(r'当前参照照片 (\S+)')
              .firstMatch(call.map((m) => m['content'] ?? '').join('\n'))
              ?.group(1),
      ];

  testWidgets('F1(a) 同会话同一张照片两次带入：两次发送都携带参照', (tester) async {
    final container = await pumpBar(tester);
    final sid = container.read(assistantControllerProvider.notifier).state.activeSessionId;
    await deliver(tester, container, sid, 'pDup');
    await sendText(tester, container, '第一句');
    await deliver(tester, container, sid, 'pDup');
    await sendText(tester, container, '第二句');
    expect(refsOf(), ['pDup', 'pDup']);
  });

  testWidgets('F1(b) 同会话第二次带入另一张照片：各自携带自己的参照', (tester) async {
    final container = await pumpBar(tester);
    final sid = container.read(assistantControllerProvider.notifier).state.activeSessionId;
    await deliver(tester, container, sid, 'pA');
    await sendText(tester, container, '第一句');
    await deliver(tester, container, sid, 'pB');
    await sendText(tester, container, '第二句');
    expect(refsOf(), ['pA', 'pB']);
  });

  testWidgets('F1(c) 草稿非空时带入预填与参照：文字原样、参照随本次发送、预填被丢弃',
      (tester) async {
    final container = await pumpBar(tester);
    final sid = container.read(assistantControllerProvider.notifier).state.activeSessionId;
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = '草稿原文';
    // deliver 写入预填+参照并 pump；草稿非空：文字不动、参照暂存、provider 清空。
    await deliver(tester, container, sid, 'pDraft');
    expect(field.controller!.text, '草稿原文');
    expect(container.read(prefilledPromptProvider), isEmpty);
    // 发送走 sendWithPhotoReference：草稿原文 + 这张照片的参照。
    await sendText(tester, container, '草稿原文');
    expect(refsOf(), ['pDraft']);
  });

  testWidgets('F1(c2) 草稿发送后输入框为空且后续 pump 不再冒出旧预填',
      (tester) async {
    final container = await pumpBar(tester);
    final sid = container.read(assistantControllerProvider.notifier).state.activeSessionId;
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = '草稿原文';
    await deliver(tester, container, sid, 'pDraft');
    await sendText(tester, container, '草稿原文');
    expect(field.controller!.text, isEmpty);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    final fieldAgain = tester.widget<TextField>(find.byType(TextField));
    expect(fieldAgain.controller!.text, isEmpty);
    expect(container.read(prefilledPromptProvider), isEmpty);
  });

  testWidgets('F1(c3) 草稿非空且只有预填（无参照）：文字保留、provider 清空、发送无参照',
      (tester) async {
    final container = await pumpBar(tester);
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = '草稿原文';
    container.read(prefilledPromptProvider.notifier).state = '不该覆盖草稿的预填';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(field.controller!.text, '草稿原文');
    expect(container.read(prefilledPromptProvider), isEmpty);
    await sendText(tester, container, '草稿原文');
    expect(refsOf(), [isNull]);
    expect(field.controller!.text, isEmpty);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
  });

  testWidgets('F1(d) 异会话参照：不取不附，仍留在 provider', (tester) async {
    final container = await pumpBar(tester);
    await deliver(tester, container, 'otherSession', 'pOther');
    expect(container.read(pendingPhotoReferenceProvider)?.photoId, 'pOther');
    await sendText(tester, container, '问一句');
    expect(refsOf(), [isNull]);
    expect(container.read(pendingPhotoReferenceProvider)?.photoId, 'pOther');
  });

  testWidgets('F1(e) 预填仍残留且字符串相同：第二次带入仍被取用', (tester) async {
    final container = await pumpBar(tester);
    final sid = container.read(assistantControllerProvider.notifier).state.activeSessionId;
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = '草稿原文';
    const prefill = '找和这张相似的照片';
    container.read(prefilledPromptProvider.notifier).state = prefill;
    await deliver(tester, container, sid, 'pSame');
    // 草稿非空的那次发送：文字原样、参照随本次发送；新语义下预填在
    // 到达帧即被丢弃，下面重新写入同一句再带，验的是「按到达取用」不吞。
    final fieldAgain = tester.widget<TextField>(find.byType(TextField));
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(refsOf(), ['pSame']);
    container.read(assistantControllerProvider.notifier).debugSetBusy(false);
    fieldAgain.controller!.clear();
    // 预填字符串与首带时相同（重新写入同一句），同会话同照片再次带入
    // ——必须按到达取用，不能因「预填没变/值与上次相同」被吞掉。
    await deliver(tester, container, sid, 'pSame', prefill: prefill);
    fieldAgain.controller!.text = '第二句';
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(refsOf(), ['pSame', 'pSame']);
  });
}

/// 可记录 AgentChannel：把每轮 wire messages 追加到外部列表供断言；
/// 空流=本轮无事件，但 controller 的 send 分支已经走过 wire 边界。
class _RecorderChannel implements AgentChannel {
  _RecorderChannel(this.calls);
  final List<List<WireMessage>> calls;

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    calls.add(messages);
  }
}

class _RefStub implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
          {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      throw StateError('not needed');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('not needed');
}
