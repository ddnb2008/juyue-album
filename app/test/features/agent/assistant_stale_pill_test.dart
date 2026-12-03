/// A11 回归锁：会话恢复时剥掉尾部残留的「正在思考…」pill。
/// 进程在回合中被杀 → blob 末尾是思考 pill → 恢复后 UI 永久「思考中」。
/// 中间 pill 是历史轮记录必须保留；history 不动；恢复时披露中断并改写 blob。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/agent_session_dao.dart' show AgentSessionRow;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';

class _NullChannel implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<Map<String, Object?>> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    throw StateError('本测试不应触发模型调用');
  }
}

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('assistant_stale_pill_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  /// 播种一条指定 entries 的会话行并经 bootstrap 恢复。
  Future<AssistantController> seedAndActivate(List<Map<String, Object?>> rawEntries,
      {List<Map<String, Object?>> history = const []}) async {
    db.agentSession.save(AgentSessionRow(
      id: 'seed-1',
      title: '残显会话',
      createdAt: 1000,
      updatedAt: 2000,
      data: jsonEncode({'v': 1, 'entries': rawEntries, 'history': history}),
    ));
    final c = AssistantController.forTest(db, _NullChannel());
    await c.bootstrap();
    return c;
  }

  Map<String, Object?> user(String t) => {'t': 'u', 'text': t};
  Map<String, Object?> thinking() => {'t': 's', 'label': '正在思考…'};
  Map<String, Object?> assistant(String t) => {'t': 'a', 'text': t};

  test('末尾的「正在思考…」在会话恢复时被剥掉并披露中断（UserBubble 保留、history 不动、blob 补披露行）',
      () async {
    final blob = jsonEncode({
      'v': 1,
      'entries': [user('帮我把这批照片清理一下'), thinking()],
      'history': [
        {'role': 'user', 'content': '帮我把这批照片清理一下'}
      ],
    });
    db.agentSession.save(AgentSessionRow(
      id: 'seed-1',
      title: '残显会话',
      createdAt: 1000,
      updatedAt: 2000,
      data: blob,
    ));
    final c = AssistantController.forTest(db, _NullChannel());
    await c.bootstrap();

    // 尾部思考 pill 被剥掉，追加中断披露行
    expect(c.state.entries, hasLength(2));
    expect(c.state.entries[0], isA<UserBubble>());
    expect((c.state.entries[0] as UserBubble).text, '帮我把这批照片清理一下');
    expect(c.state.entries[1], isA<SystemNoteEntry>());
    expect((c.state.entries[1] as SystemNoteEntry).text,
        kRecoveredInterruptedNote);
    // history 不动
    expect(c.state.history, hasLength(1));
    // 恢复当次改写库内 blob：补披露行、剥思考 pill
    final after = db.agentSession.loadData('seed-1')!;
    expect(after, isNot(blob));
    expect(after, contains('上一轮未完成'));
    expect(after, isNot(contains('正在思考…')));
  });

  test('中间的「正在思考…」保留：[User, Pill, Assistant] 三条全存活', () async {
    final seed = jsonEncode({
      'v': 1,
      'entries': [user('第一句'), thinking(), assistant('好的，已处理')],
      'history': [],
    });
    final c = await seedAndActivate(
        [user('第一句'), thinking(), assistant('好的，已处理')]);

    expect(c.state.entries, hasLength(3));
    expect(c.state.entries[0], isA<UserBubble>());
    expect(c.state.entries[1], isA<StatusPill>());
    expect((c.state.entries[1] as StatusPill).label, '正在思考…');
    expect(c.state.entries[2], isA<AssistantBubble>());
    // 无剥除、无检查点 → 不披露、不改写库内 blob
    expect(db.agentSession.loadData('seed-1'), seed);
  });

  test('连续多个尾部 pill 全剥：[User, Pill, Pill] 只剩 User + 披露行', () async {
    final c =
        await seedAndActivate([user('第一句'), thinking(), thinking()]);

    expect(c.state.entries, hasLength(2));
    expect(c.state.entries[0], isA<UserBubble>());
    expect((c.state.entries[1] as SystemNoteEntry).text,
        kRecoveredInterruptedNote);
  });
}
