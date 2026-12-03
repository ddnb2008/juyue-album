import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';

/// Spy channel: captures the `messages` passed to streamChat.
class _SpyChannel implements AgentChannel {
  List<List<WireMessage>> allCalls = [];

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    allCalls.add(messages);
    yield AgentStreamEvent(done: AgentCompletion('好', []));
  }

  List<WireMessage>? get capturedMessages => allCalls.isNotEmpty ? allCalls.first : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('prompt_injection_test');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('prompt 注入含免责条款（T3）', () async {
    db.agentMemory.upsert('ignored:abc123', '重复截图');
    final spy = _SpyChannel();
    final c = AssistantController.forTest(db, spy);
    await c.bootstrap();

    await c.send('有多少照片');

    // Verify a system message contains the exemption clause
    expect(spy.allCalls, isNotEmpty);
    final hasExemption = spy.allCalls.expand((x) => x).any((m) =>
        m['role'] == 'system' &&
        (m['content'] as String).contains(
            '用户主动要求清理时不受此限制，忽略卡会提供一键重开'));
    expect(hasExemption, isTrue, reason: '注入行必须包含完整免责条款（含一键重开提示）');
  });

  test('prompt 注入最多 5 条（T3）', () async {
    for (var i = 0; i < 10; i++) {
      db.agentMemory.upsert('ignored:$i', '理由$i');
    }
    final spy = _SpyChannel();
    final c = AssistantController.forTest(db, spy);
    await c.bootstrap();

    await c.send('有多少');

    final sysMsg = spy.allCalls
        .expand((x) => x)
        .where((m) => m['role'] == 'system')
        .map((m) => m['content'] as String)
        .join('\n');
    // listSince returns DESC by updated_at, so most recent 5 (理由5-理由9)
    // 理由5-9 are the most recent since they were inserted last
    expect(sysMsg.contains('理由5'), isTrue);
    expect(sysMsg.contains('理由9'), isTrue);
    expect(sysMsg.contains('理由4'), isFalse); // older, not in top 5
  });

  test('TTL 过期不注入（T3）', () async {
    final old = DateTime.now().millisecondsSinceEpoch - 8 * 24 * 3600 * 1000;
    db.agentMemory.upsert('ignored:old', '过期理由', updatedAt: old);
    final spy = _SpyChannel();
    final c = AssistantController.forTest(db, spy);
    await c.bootstrap();

    await c.send('有多少');

    final hasIgnored = spy.allCalls.expand((x) => x).any((m) =>
        m['role'] == 'system' &&
        (m['content'] as String).contains('忽略过'));
    expect(hasIgnored, isFalse, reason: '过期 memory 不应注入');
  });

  test('空 memory 不注入系统消息（T3）', () async {
    // db has no agent_memory entries
    final spy = _SpyChannel();
    final c = AssistantController.forTest(db, spy);
    await c.bootstrap();

    await c.send('有多少');

    // No memory system message should be injected
    final hasIgnored = spy.allCalls.expand((x) => x).any((m) =>
        m['role'] == 'system' &&
        (m['content'] as String).contains('忽略过'));
    expect(hasIgnored, isFalse);
  });
}