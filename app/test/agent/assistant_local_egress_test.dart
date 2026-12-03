// 本地档聊天/会话命名零出口锁（2026-11-13）：三个聊天入口与自动
// 会话命名都不得把用户文本、历史、工具结果或缩略图发到云端。
// 本文件只新增测试，不改既有断言（Tests add-only）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'scripted_agent_channel.dart';

class _CountingChannel implements AgentChannel {
  int calls = 0;

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    calls++;
    yield AgentStreamEvent(done: AgentCompletion('云端回复', const []));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({'active_mode': 'local'});
    tmp = Directory.systemTemp.createTempSync('assistant_local_egress_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('本地档：send 零 streamChat，拒绝气泡无残留思考状态', () async {
    final ch = _CountingChannel();
    final c = AssistantController.forTest(db, ch);
    await c.bootstrap();
    await c.send('一条普通问题');

    expect(ch.calls, 0, reason: '主通道与命名通道都不得构造云端请求');
    expect(c.state.busy, isFalse);
    expect(c.state.entries.whereType<StatusPill>(), isEmpty,
        reason: '思考气泡必须撤掉，不能留下永久 running 观感');
    expect(c.state.entries.whereType<AssistantBubble>().single.text,
        AssistantController.kLocalChatDisabled);
    final blob = db.agentSession.loadData(c.state.activeSessionId);
    expect(blob, isNotNull, reason: '本地档拒绝也要落库会话行');
    expect(blob, contains(AssistantController.kLocalChatDisabled));
  });

  test('本地档：编辑重发/重试零 streamChat，思考气泡被撤掉', () async {
    final ch = _CountingChannel();
    final c = AssistantController.forTest(db, ch);
    await c.bootstrap();
    c.debugAddUserBubble('旧问题');
    c.debugAddAssistantBubble('旧回复');

    await c.editAndResend('旧问题', '改后的话');
    expect(ch.calls, 0);
    expect(c.state.entries.whereType<StatusPill>(), isEmpty,
        reason: '从未写入思考气泡');
    expect(c.state.entries.whereType<AssistantBubble>().last.text,
        AssistantController.kLocalChatDisabled);

    await c.retryFrom('旧问题');
    expect(ch.calls, 0);
    expect(c.state.entries.whereType<StatusPill>(), isEmpty);
    expect(c.state.entries.whereType<AssistantBubble>().last.text,
        AssistantController.kLocalChatDisabled);
    // 原轮气泡原样保留；拒绝只追加一条说明。
    expect(c.state.entries.whereType<UserBubble>().single.text, '旧问题');
    expect(c.state.entries.whereType<AssistantBubble>().first.text, '旧回复');
    expect(c.state.entries.whereType<UserBubble>().any((e) => e.text == '改后的话'),
        isFalse);
    final blob = db.agentSession.loadData(c.state.activeSessionId);
    expect(blob, isNotNull, reason: '本地档拒绝也要落库会话行');
    expect(blob, contains('旧回复'));
    expect(blob, contains(AssistantController.kLocalChatDisabled));
    expect(blob, isNot(contains('改后的话')));
  });

  test('本地档：chooseDisambigGroup 零 streamChat、卡仍 pending、blob 无 executed',
      () async {
    final ch = _CountingChannel();
    final c = AssistantController.forTest(db, ch);
    await c.bootstrap();
    c.injectDisambiguationForProbe([
      ['SYNTH-A', 'SYNTH-B']
    ]);
    await c.chooseDisambigGroup(
        c.state.entries.whereType<DisambigCard>().single, 0);
    expect(ch.calls, 0);
    expect(c.state.entries.whereType<DisambigCard>().single.phase, CardPhase.pending);
    expect(c.state.entries.whereType<AssistantBubble>().length, 1);
    final blob = db.agentSession.loadData(c.state.activeSessionId)!;
    expect(blob, isNot(contains('executed')));
  });

  test('云端档自动命名照常；本地档不会借命名出口外发', () async {
    SharedPreferences.setMockInitialValues({});
    final nameCalls = <List<WireMessage>>[];
    final mainCalls = <List<WireMessage>>[];
    final c = AssistantController.forTest(
      db,
      ScriptedAgentChannel(
        batches: [
          [AgentStreamEvent(done: AgentCompletion('云端回复', const []))],
        ],
        recordCallsTo: mainCalls,
      ),
      nameChannel: ScriptedAgentChannel(recordCallsTo: nameCalls),
    );
    await c.bootstrap();
    await c.send('这是一条普通的首轮问题');
    // 命名是 fire-and-forget：等它真正落完再断言，避免把异步窗口误判为零调用。
    for (var i = 0; i < 20 && nameCalls.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(nameCalls.length, 1, reason: '云端档独立命名通道照常工作');

    // 同一实例轮中切到本地档：新会话的自动命名不得再走云端命名器。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('active_mode', 'local');
    c.newSession();
    expect(c.state.busy, isFalse, reason: '上一轮已结束，可建新会话');
    final before = (mainCalls.length, nameCalls.length);
    await c.send('本地档下不该出端');
    expect((mainCalls.length, nameCalls.length), before,
        reason: '本地档既不聊云端也不发云端命名请求');
    expect(c.state.entries.whereType<AssistantBubble>().single.text,
        AssistantController.kLocalChatDisabled);
  });

  test('静态模式门只认持久化 cloud 档', () async {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    expect(await AssistantController.cloudChatAllowed(), isTrue);
    SharedPreferences.setMockInitialValues({'active_mode': 'local'});
    expect(await AssistantController.cloudChatAllowed(), isFalse);
  });

  test('轮中切档：cancelRound 停止本轮，不追加云端调用，终态已停止', () async {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    final gate = Completer<void>();
    final calls = <List<WireMessage>>[];
    final ch = ScriptedAgentChannel(
      batches: [
        [AgentStreamEvent(done: AgentCompletion('云端回复', const []))],
      ],
      gateBefore: {1: gate},
      recordCallsTo: calls,
    );
    final c = AssistantController.forTest(db, ch);
    await c.bootstrap();
    final f = c.send('首轮提问');
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(c.state.busy, isTrue);
    final before = calls.length;

    // 切到本地档并调同一个 cancelRound（生产切档 tile 的语义）。
    final sp = await SharedPreferences.getInstance();
    await sp.setString('active_mode', 'local');
    c.cancelRound();
    expect(c.debugCancelRoundCalls, 1);

    // R8 (a)：ScriptedAgentChannel 无网络取消，门放行后帧前检查点才停。
    gate.complete();
    await f;
    expect(calls.length, before, reason: '停止后不得再发第二轮模型请求');
    expect(c.state.busy, isFalse);
    expect(c.state.entries.whereType<StatusPill>().last.label, '已停止');
    expect(c.state.entries.whereType<AssistantBubble>(), isEmpty,
        reason: '取消轮不冒英文异常也不落终答');

    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  });
}
