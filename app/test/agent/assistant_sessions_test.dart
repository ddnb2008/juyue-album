import 'dart:async';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/agent_session_dao.dart' show AgentSessionRow;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/agent/agent_loop.dart'
    show AgentLoopEvent;
import 'scripted_agent_channel.dart';

/// 轮询直到条件满足或超时。
Future<void> pollUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
  Duration interval = const Duration(milliseconds: 50),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(interval);
  }
  throw StateError('pollUntil timeout: condition not satisfied');
}

class _EchoChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    yield AgentStreamEvent(contentDelta: '好的');
    yield AgentStreamEvent(
        done: AgentCompletion('好的', const []));
  }
}

class _DoneChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    yield AgentStreamEvent(done: AgentCompletion('好的', const []));
  }
}

class _NameOkChannel implements AgentChannel {
  int calls = 0;
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    calls++;
    yield AgentStreamEvent(contentDelta: '海边整理');
    yield AgentStreamEvent(done: AgentCompletion('海边整理', const []));
  }
}

class _NameFailChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    throw AgentApiException('429 too busy');
  }
}

class _NameDelayedOkChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    yield AgentStreamEvent(done: AgentCompletion('海边整理', const []));
  }
}
void main() {
  late AppDatabase db;
  late Directory tmp;
  late AssistantController c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('assistant_sessions_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    c = AssistantController.forTest(db, _EchoChannel());
    await c.bootstrap(); // 无历史会话 → 新建空会话
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('bootstrap 空库新建会话；重开恢复最新会话（T24/拍板①）', () async {
    expect(c.state.entries, isEmpty);
    expect(c.state.activeSessionId, isNotEmpty);
    expect(c.state.title, '新会话');
    await c.send('帮我看看照片');
    final firstId = c.state.activeSessionId;
    final c2 = AssistantController.forTest(db, _EchoChannel());
    await c2.bootstrap();
    expect(c2.state.activeSessionId, firstId); // latest 恢复
    expect(c2.state.entries, isNotEmpty); // entries 持久化回来
    expect(c2.state.history, isNotEmpty); // history 持久化回来
  });

  test('newSession/switchSession：切换恢复另一会话内容（对比场景）', () async {
    await c.send('第一个会话内容');
    final idA = c.state.activeSessionId;
    c.newSession();
    final idB = c.state.activeSessionId;
    expect(idB, isNot(idA));
    expect(c.state.entries, isEmpty); // 新会话干净
    await c.send('第二个会话');
    c.switchSession(idA);
    expect(
        c.state.entries
            .whereType<UserBubble>()
            .map((e) => e.text)
            .first,
        '第一个会话内容'); // 切回内容在
  });

  test('确认卡跨重启仍可执行（id 匹配 + 陈旧守卫不炸）', () async {
    final p = CleanupProposal(['ghost1'], '旧提案', id: 'old-1');
    c.debugAddConfirmCard(p);
    await c.send('聊聊'); // 触发 LoopDone 落库
    final c2 = AssistantController.forTest(db, _EchoChannel());
    await c2.bootstrap();
    final card = c2.state.entries.whereType<ConfirmCard>().single;
    c2.executeProposal(card.proposal); // ghost 不在库 → n==0 提示已清理过
    expect(
        c2.state.entries
            .whereType<AssistantBubble>()
            .last
            .text,
        contains('已经清理过'));
  });

  test('renameSession/deleteSession（删活跃切最新余会话）', () async {
    await c.send('A');
    final idA = c.state.activeSessionId;
    c.newSession();
    await c.send('B');
    final idB = c.state.activeSessionId;
    c.renameSession(idB, '重要对话');
    expect(db.agentSession.listAll().firstWhere((r) => r.id == idB).title,
        '重要对话');
    c.deleteSession(idB); // 删活跃 → 切到 idA
    expect(c.state.activeSessionId, idA);
    expect(db.agentSession.listAll().map((r) => r.id), [idA]);
    c.deleteSession(idA); // 全删 → 新建空会话
    expect(c.state.activeSessionId, isNot(idA));
    expect(c.state.entries, isEmpty);
  });

  test('busy 中 newSession/switchSession 被忽略（真 busy 态）', () async {
    await c.send('第一句');
    final idA = c.state.activeSessionId;
    final fut = c.send('第二句'); // 同步前缀已置 busy=true，首个 await 挂起
    expect(c.state.busy, isTrue); // 锁前提：确实在忙
    c.newSession();
    c.switchSession('whatever');
    expect(c.state.activeSessionId, idA); // busy 守卫拦住两路
    await fut;
    expect(c.state.busy, isFalse);
    // 非忙时新建正常（原用例的有效断言收编于此）
    c.newSession();
    expect(c.state.activeSessionId, isNot(idA));
  });

  test('_decodeBlob 坏 blob 按空会话处理不炸（修轮 MINOR②）', () async {
    await c.send('正常内容'); // LoopDone 落库出行
    final id = c.state.activeSessionId;
    db.db.execute("UPDATE agent_session SET data = '{{{' WHERE id = ?", [id]);
    final c2 = AssistantController.forTest(db, _EchoChannel());
    await c2.bootstrap();
    expect(c2.state.entries, isEmpty); // 坏 JSON → 空会话
    expect(c2.state.activeSessionId, id); // 会话身份保留
    // 未知条目类型：混入未来类型只丢该条不炸整会话
    db.db.execute(
        "UPDATE agent_session SET data = '{\"entries\":[{\"t\":\"future\"},{\"t\":\"u\",\"text\":\"好\"}],\"history\":[]}' WHERE id = ?",
        [id]);
    final c3 = AssistantController.forTest(db, _EchoChannel());
    await c3.bootstrap();
    expect(c3.state.entries, hasLength(1)); // 只剩 UserBubble
    expect(c3.state.entries.single, isA<UserBubble>());
  });

  test('自动命名成功：首个 LoopDone 后 title 更新并落库（T26/拍板②）',
      () async {
    final ch = _NameOkChannel();
    final c3 = AssistantController.forTest(db, _DoneChannel(),
        nameChannel: ch);
    await c3.bootstrap();
    await c3.send('帮我把海边的照片整理一下');
    await pollUntil(() => c3.state.title == '海边整理');
    expect(c3.state.title, '海边整理');
    expect(
        db.agentSession
            .listAll()
            .firstWhere((r) => r.id == c3.state.activeSessionId)
            .title,
        '海边整理');
    expect(ch.calls, 1); // 只有命名调用走了命名桩
    await c3.send('再来一条');
    // 第二条消息不命名，验证计数仍是 1（同步检查，无需延迟）
    expect(ch.calls, 1); // 已命名后不再重复命名
  });

  test('自动命名失败：静默降级首条用户消息 12 字（T26/拍板②）', () async {
    final c4 = AssistantController.forTest(db, _DoneChannel(),
        nameChannel: _NameFailChannel());
    await c4.bootstrap();
    await c4.send('这是一条特别长的首条消息用来验证降级截断逻辑是否正确');
    await pollUntil(() => c4.state.title == '这是一条特别长的首条消息');
    expect(c4.state.title, '这是一条特别长的首条消息'); // 12 字符
  });

  test('命名窗口内切会话：命名不写错会话（修轮 MINOR / B3-12 首句占位）', () async {
    final c5 = AssistantController.forTest(db, _DoneChannel(),
        nameChannel: _NameDelayedOkChannel());
    await c5.bootstrap();
    await c5.send('帮我把海边的照片整理一下'); // 命名已在 200ms 窗口中飞行
    final idB = c5.state.activeSessionId;
    // B3-12：首句立即占位，旧会话的标题从「新会话」变为首句（12 字）。
    expect(c5.state.title, '帮我把海边的照片整理一下');
    c5.newSession(); // 窗口内切到新会话（title 也是「新会话」）
    expect(c5.state.title, '新会话'); // 新会话未被旧命名污染
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(c5.state.title, '新会话'); // 旧回调醒来也不写新会话
    expect(
        db.agentSession.listAll().firstWhere((r) => r.id == idB).title,
        '帮我把海边的照片整理一下'); // 旧会话首句占位不变
  });

  test('空会话不物化：反复新建不落库，有内容后才物化（2026-10-07 真机反馈）',
      () async {
    c.newSession();
    c.newSession();
    c.newSession();
    expect(db.agentSession.listAll(), isEmpty); // 空·未命名会话不落库
    expect(c.state.sessions, isEmpty);
    await c.send('第一句'); // LoopDone 检查点 → 物化
    expect(db.agentSession.listAll(), isNotEmpty);
    expect(c.state.sessions, isNotEmpty);
  });

  test('checkpoint 恢复当次不新增会话行、updated_at 前进、30MB 淘汰仍由 _persist 统一触发',
      () async {
    // 会话 A 有真问题并物化；用另一个 controller 制造未完回合的检查点。
    await c.send('第一句');
    final sid = c.state.activeSessionId;
    final before = db.agentSession.findById(sid)!;
    final gate = Completer<void>();
    final pending = AssistantController.forTest(
        db, ScriptedAgentChannel(batches: const [], gateBefore: {1: gate}),
        nameChannel: ScriptedAgentChannel(batches: const []));
    await pending.bootstrap();
    unawaited(pending.send('未完成的问题'));
    await pollUntil(() {
      final raw = db.agentSession.loadData(sid);
      if (raw == null) return false;
      final obj = jsonDecode(raw) as Map<String, dynamic>;
      return obj.containsKey('turn');
    });

    final rowCount = db.agentSession.listAll().length;
    final restored = AssistantController.forTest(db, _EchoChannel());
    await restored.bootstrap();
    expect(db.agentSession.listAll(), hasLength(rowCount),
        reason: '恢复只改 blob，不新增会话行');
    final rowAfter = db.agentSession.findById(sid)!;
    expect(rowAfter.createdAt, before.createdAt);
    expect(rowAfter.updatedAt, greaterThan(before.updatedAt));
    final blob = jsonDecode(db.agentSession.loadData(sid)!) as Map<String, dynamic>;
    expect(blob.containsKey('turn'), isFalse);
    expect(blob['entries'], isA<List>());
    gate.complete();
  });

  test('A3-4：跨会话恢复旧 executed 清理卡转 closed，指纹不写、blob 落 closed',
      () async {
    final p = CleanupProposal(['p1', 'p2'], '重复', id: 'closed-restore');
    final card = ConfirmCard(p, CardPhase.executed, executedIds: ['p2']);
    final blob = jsonEncode({
      'v': 1,
      'entries': [
        {'t': 'u', 'text': '帮我清理'},
        card.toJson(),
      ],
      'history': <Object?>[],
    });
    // 先有活跃会话（bootstrap 造的），再写一个待恢复的旧会话。
    db.agentSession.save(AgentSessionRow(
        id: 'old-session',
        title: '旧会话',
        createdAt: 1,
        updatedAt: 2,
        data: blob));

    c.switchSession('old-session');
    final restored = c.state.entries.whereType<ConfirmCard>().single;
    expect(restored.phase, CardPhase.closed);
    expect(restored.executedIds, ['p2']);
    // 恢复不写忽略指纹，不产生「撤销忽略」入口。
    expect(db.agentMemory.countLike('ignored:'), 0);

    final stored = jsonDecode(db.agentSession.loadData('old-session')!)
        as Map<String, dynamic>;
    final storedCards = (stored['entries'] as List)
        .where((e) => e is Map && e['t'] == 'c')
        .toList();
    expect(storedCards, hasLength(1));
    expect(storedCards.first['phase'], 'closed');
    expect(storedCards.first['ex'], ['p2']);
  });

  test('A3-4b：正常完成轮里只有旧 executed 卡收起——不谎报中断，卡仍落 closed', () async {
    final p = CleanupProposal(['p1', 'p2'], '重复', id: 'truthful-note-normal');
    final card = ConfirmCard(p, CardPhase.executed, executedIds: ['p2']);
    final blob = jsonEncode({
      'v': 1,
      'entries': [
        {'t': 'u', 'text': '帮我清理'},
        {'t': 'a', 'text': '已清理'},
        {'t': 's', 'label': '完成'},
        card.toJson(),
      ],
      'history': <Object?>[],
    });
    db.agentSession.save(AgentSessionRow(
        id: 'normal-finish-session',
        title: '正常结束',
        createdAt: 1,
        updatedAt: 2,
        data: blob));

    c.switchSession('normal-finish-session');
    final restored = c.state.entries.whereType<ConfirmCard>().single;
    expect(restored.phase, CardPhase.closed);
    expect(restored.executedIds, ['p2']);
    expect(c.state.entries
        .whereType<SystemNoteEntry>()
        .where((e) => e.text == kRecoveredInterruptedNote), isEmpty);

    // 卡归一仍整份覆写：turn 键不出现、closed 与 ex 落库。
    final stored = jsonDecode(db.agentSession.loadData('normal-finish-session')!)
        as Map<String, dynamic>;
    expect(stored.containsKey('turn'), isFalse);
    final storedCards = (stored['entries'] as List)
        .where((e) => e is Map && e['t'] == 'c')
        .toList();
    expect(storedCards, hasLength(1));
    expect(storedCards.first['phase'], 'closed');
    expect(storedCards.first['ex'], ['p2']);
  });

  test('A3-4b：中断轮里的旧卡仍收起，且恰好一条中断披露行', () async {
    final p = CleanupProposal(['p1', 'p2'], '重复', id: 'truthful-note-interrupted');
    final card = ConfirmCard(p, CardPhase.executed, executedIds: ['p2']);
    final entries = [
      {'t': 'u', 'text': '帮我清理'},
      {'t': 'a', 'text': '已清理'},
      card.toJson(),
    ];
    final blob = jsonEncode({
      'v': 1,
      'entries': entries,
      'history': <Object?>[],
      'turn': {
        'entries': entries,
        'history': <Object?>[],
        'preCount': 1,
        'factSummary': '',
        'auditLines': <String>[],
      },
    });
    db.agentSession.save(AgentSessionRow(
        id: 'interrupted-session',
        title: '中断会话',
        createdAt: 1,
        updatedAt: 2,
        data: blob));

    c.switchSession('interrupted-session');
    expect(c.state.entries.whereType<ConfirmCard>().single.phase, CardPhase.closed);
    expect(c.state.entries
        .whereType<SystemNoteEntry>()
        .where((e) => e.text == kRecoveredInterruptedNote), hasLength(1));

    final stored = jsonDecode(db.agentSession.loadData('interrupted-session')!)
        as Map<String, dynamic>;
    expect(stored.containsKey('turn'), isFalse);
    expect((stored['entries'] as List)
        .where((e) => e is Map && e['text'] == kRecoveredInterruptedNote),
    hasLength(1));
  });

  group('缺陷①验证销案：会话生命周期 blob 完好性六用例', () {
    test('1. 切换不清源：A→B→A 后 A/B blob entries+history 逐项相等', () async {
      // 播种 A
      await c.send('A 的第一句话');
      final idA = c.state.activeSessionId;
      final aEntries = c.state.entries.length;
      final aHistory = c.state.history.length;
      expect(aEntries, greaterThan(0));
      expect(aHistory, greaterThan(0));

      // 切到 B 并播种
      c.newSession();
      final idB = c.state.activeSessionId;
      await c.send('B 的第一句话');
      final bEntries = c.state.entries.length;
      final bHistory = c.state.history.length;
      expect(bEntries, greaterThan(0));
      expect(bHistory, greaterThan(0));

      // A→B→A 切换
      c.switchSession(idA);
      c.switchSession(idB);
      c.switchSession(idA);

      // 验证 A blob 完好
      final blobA = db.agentSession.loadData(idA);
      expect(blobA, isNotNull);
      final decodedA = jsonDecode(blobA!) as Map<String, dynamic>;
      expect(decodedA['entries'], isList);
      expect(decodedA['history'], isList);
      expect((decodedA['entries'] as List).length, aEntries);
      expect((decodedA['history'] as List).length, aHistory);

      // 验证 B blob 完好
      final blobB = db.agentSession.loadData(idB);
      expect(blobB, isNotNull);
      final decodedB = jsonDecode(blobB!) as Map<String, dynamic>;
      expect((decodedB['entries'] as List).length, bEntries);
      expect((decodedB['history'] as List).length, bHistory);
    });

    test('2. newSession 不清源：active=A 有内容 → newSession → A blob 完好且不新增空行',
        () async {
      await c.send('A 的内容');
      final idA = c.state.activeSessionId;
      final aEntries = c.state.entries.length;
      final aHistory = c.state.history.length;
      final rowCountBefore = db.agentSession.listAll().length;

      c.newSession();

      // A blob 完好
      final blobA = db.agentSession.loadData(idA);
      expect(blobA, isNotNull);
      final decodedA = jsonDecode(blobA!) as Map<String, dynamic>;
      expect((decodedA['entries'] as List).length, aEntries);
      expect((decodedA['history'] as List).length, aHistory);

      // 不新增空行（35dfd6f 守卫语义）
      final rowCountAfter = db.agentSession.listAll().length;
      expect(rowCountAfter, rowCountBefore); // 新会话未物化，行数不变
    });

    test('3. deleteSession(非当前) 不清当前：删 B 后 A blob 完好，B 行消失', () async {
      await c.send('A 的内容');
      final idA = c.state.activeSessionId;
      final aEntries = c.state.entries.length;

      c.newSession();
      final idB = c.state.activeSessionId;
      await c.send('B 的内容');

      c.switchSession(idA); // 切回 A
      c.deleteSession(idB); // 删非当前

      // A blob 完好
      final blobA = db.agentSession.loadData(idA);
      expect(blobA, isNotNull);
      final decodedA = jsonDecode(blobA!) as Map<String, dynamic>;
      expect((decodedA['entries'] as List).length, aEntries);

      // B 行消失
      expect(db.agentSession.loadData(idB), isNull);
      expect(db.agentSession.listAll().map((r) => r.id), isNot(contains(idB)));
    });

    test('4. deleteSession(当前) 自动切换不碰余会话：删 A 后 B blob 完好', () async {
      await c.send('A 的内容');
      final idA = c.state.activeSessionId;

      c.newSession();
      final idB = c.state.activeSessionId;
      await c.send('B 的内容');
      final bEntries = c.state.entries.length;
      final bHistory = c.state.history.length;

      c.switchSession(idA); // 切回 A
      c.deleteSession(idA); // 删当前 → 自动切到 B

      expect(c.state.activeSessionId, idB);

      // B blob 完好未触碰
      final blobB = db.agentSession.loadData(idB);
      expect(blobB, isNotNull);
      final decodedB = jsonDecode(blobB!) as Map<String, dynamic>;
      expect((decodedB['entries'] as List).length, bEntries);
      expect((decodedB['history'] as List).length, bHistory);
    });

    test('5. renameSession 两条路径后各会话 blob 完好', () async {
      await c.send('A 的内容');
      final idA = c.state.activeSessionId;
      final aEntries = c.state.entries.length;

      c.newSession();
      final idB = c.state.activeSessionId;
      await c.send('B 的内容');
      final bEntries = c.state.entries.length;

      // 改名当前会话
      c.renameSession(idB, 'B 新名');
      final blobB1 = db.agentSession.loadData(idB);
      expect(blobB1, isNotNull);
      final decodedB1 = jsonDecode(blobB1!) as Map<String, dynamic>;
      expect((decodedB1['entries'] as List).length, bEntries);

      // 改名非当前会话
      c.renameSession(idA, 'A 新名');
      final blobA = db.agentSession.loadData(idA);
      expect(blobA, isNotNull);
      final decodedA = jsonDecode(blobA!) as Map<String, dynamic>;
      expect((decodedA['entries'] as List).length, aEntries);

      // 再次检查 B 未被影响
      final blobB2 = db.agentSession.loadData(idB);
      expect(blobB2, isNotNull);
      final decodedB2 = jsonDecode(blobB2!) as Map<String, dynamic>;
      expect((decodedB2['entries'] as List).length, bEntries);
    });

    test('6. clearChat 语义保留：clearChat 后 blob 变空且 loadData 解出空 entries/history',
        () async {
      // 先物化会话（send → LoopDone）
      await c.send('要清理的内容');
      final id = c.state.activeSessionId;
      expect(c.state.entries, isNotEmpty);
      expect(c.state.history, isNotEmpty);

      // 验证落库
      final blobBefore = db.agentSession.loadData(id);
      expect(blobBefore, isNotNull);
      final decodedBefore = jsonDecode(blobBefore!) as Map<String, dynamic>;
      expect((decodedBefore['entries'] as List), isNotEmpty);

      // 清空
      c.clearChat();

      // 验证 blob 变空
      final blobAfter = db.agentSession.loadData(id);
      expect(blobAfter, isNotNull); // 行还在
      final decodedAfter = jsonDecode(blobAfter!) as Map<String, dynamic>;
      expect((decodedAfter['entries'] as List), isEmpty);
      expect((decodedAfter['history'] as List), isEmpty);

      // 验证 state 也空
      expect(c.state.entries, isEmpty);
      expect(c.state.history, isEmpty);
    });
  });

  // B1-7：busy 中卡片动作即时落检查点，重建同会话 controller 验证恢复态。
  test('B1-7：busy 中忽略清理卡后重建 controller，卡相位与 entries 恢复', () async {
    final events = StreamController<AgentLoopEvent>();
    final busy = AssistantController.forTest(db, _DoneChannel(),
        debugLoopEvents: events.stream);
    await busy.bootstrap();
    final sid = busy.state.activeSessionId;
    final round = busy.send('检查重复照片');
    while (!busy.state.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await pollUntil(() {
      final raw = db.agentSession.loadData(sid);
      return raw != null && raw.contains('"turn"');
    });
    final p = CleanupProposal(['p1'], '测试', id: 'b17-sessions-ignore');
    busy.debugAddConfirmCard(p); // 回合在飞时种卡
    busy.ignoreProposal(p);
    expect(busy.state.busy, isTrue, reason: '不绕过 busy 守卫切会话');
    expect(busy.state.entries.whereType<ConfirmCard>().single.phase,
        CardPhase.ignored);
    // 回合仍在飞（不注入 LoopDone）——模拟进程被杀后的检查点恢复。
    final restored = AssistantController.forTest(db, _EchoChannel());
    await restored.bootstrap();
    expect(restored.state.activeSessionId, sid);
    final card = restored.state.entries.whereType<ConfirmCard>().single;
    expect(card.proposal.id, 'b17-sessions-ignore');
    expect(card.phase, CardPhase.ignored);
    expect(restored.state.entries
        .whereType<SystemNoteEntry>()
        .where((e) => e.text == kRecoveredInterruptedNote), hasLength(1));
    await events.close();
    unawaited(round);
  });
}
