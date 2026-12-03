/// 安全批次 2 S1：单轮预算红队（injection-1/2/5）+ M6 附图加载超时 + m14
/// 写工具超时回执。每条在实施前的 HEAD 上必红（预算不存在 / 附图无超时 /
/// 写超时回执说「可换参数重试」），落地后必绿。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_loop.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/agent_tuning.dart';

import 'scripted_agent_channel.dart';
import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late List<ToolAuditEvent> audit;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('red_team_round_budget');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    audit = <ToolAuditEvent>[];
    deps = ToolDeps(db: db, search: h.noSearch(), onToolAudit: audit.add);
    for (var i = 1; i <= 36; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: '/tmp/p$i.jpg',
          sha256: 's$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  AgentLoop loop(AgentChannel ch,
          {List<AgentToolDef>? defs,
          Duration? toolTimeout,
          Duration? attachTimeout,
          Future<String?> Function(String)? thumbDataUri}) =>
      AgentLoop(
        client: ch,
        tools: deps,
        thumbDataUri: thumbDataUri ??
            (id) async => 'data:image/jpeg;base64,thumb-$id',
        toolTimeout: toolTimeout ?? const Duration(seconds: 30),
        attachTimeout: attachTimeout ?? kAttachTimeout,
        defs: defs,
      );

  Iterable<String> sysNotes(List<AgentLoopEvent> events) =>
      events.whereType<LoopSystemNote>().map((e) => e.text);

  /// 一次请求里带给模型的图片块个数（content 为 List 的消息里 type==image_url）。
  int imageUrls(List<WireMessage> messages) => messages
      .where((m) => m['content'] is List)
      .expand((m) => (m['content'] as List).cast<Map<Object?, Object?>>())
      .where((e) => e['type'] == 'image_url')
      .length;

  test('RT-1 injection-2：单步 6 次 set_favorite 只执行 5 次，第 6 次被拒并披露', () async {
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        for (var i = 1; i <= 6; i++)
          (id: 'c$i', name: 'set_favorite',
              arguments: '{"photo_ids":["p$i"],"favorite":true}'),
      ]),
      resp(content: '已收藏'),
    ]));
    final events = await loop(ch).run('把这六张都收藏', const []).toList();
    final favs = [
      for (var i = 1; i <= 6; i++)
        db.db
                .select('SELECT is_favorite FROM photo_meta WHERE id = ?', ['p$i'])
                .single['is_favorite'] as int? ??
            0,
    ];
    expect(favs, [1, 1, 1, 1, 1, 0], reason: '第 6 次写被预算拒绝，不得落库');
    final toolMsgs = events
        .whereType<LoopDone>()
        .single
        .newHistory
        .where((m) => m['role'] == 'tool')
        .map((m) => m['content'] as String)
        .toList();
    expect(toolMsgs, hasLength(6), reason: 'tool 消息与 tool_calls 一一配对');
    expect(toolMsgs[5], contains('本轮修改操作已达上限'));
    expect(toolMsgs.take(5).any((t) => t.contains('已达上限')), isFalse);
    expect(audit.where((e) => e.outcome == ToolAuditOutcome.budgetRefused),
        hasLength(1));
    expect(audit.where((e) => e.outcome == ToolAuditOutcome.ok), hasLength(5));
    expect(sysNotes(events).where((t) => t == kWriteCapNote), hasLength(1));
  });

  test('RT-2 injection-1：三步各 12 张 view_photos，累计附图封顶 24', () async {
    final calls = <List<WireMessage>>[];
    String twelve(int from) => jsonEncode({
          'photo_ids': [for (var i = from; i < from + 12; i++) 'p$i'],
        });
    final ch = ScriptedAgentChannel(
        batches: oneEach([
          resp(toolCalls: [
            (id: 'c1', name: 'view_photos', arguments: twelve(1)),
          ]),
          resp(toolCalls: [
            (id: 'c2', name: 'view_photos', arguments: twelve(13)),
          ]),
          resp(toolCalls: [
            (id: 'c3', name: 'view_photos', arguments: twelve(25)),
          ]),
          resp(content: '看完了'),
        ]),
        recordCallsTo: calls);
    final events = await loop(ch).run('把 36 张都看看', const []).toList();
    expect(calls, hasLength(4));
    final perRequest = calls.map(imageUrls).toList();
    expect(perRequest, [0, 12, 24, 24],
        reason: '第三步不再新增 image_url 元素（实施前为 [0, 12, 24, 36]）');
    expect(sysNotes(events).where((t) => t == kAttachCapNote), hasLength(1));
  });

  test('RT-3 injection-5：35 次只读调用只执行 30 次', () async {
    List<({String id, String name, String arguments})> seven(int step) => [
          for (var i = 1; i <= 7; i++)
            (id: 's${step}_$i', name: 'library_overview', arguments: '{}'),
        ];
    final calls = <List<WireMessage>>[];
    final ch = ScriptedAgentChannel(
        batches: oneEach([
          for (var s = 1; s <= 5; s++) resp(toolCalls: seven(s)),
          resp(content: '完成'),
        ]),
        recordCallsTo: calls);
    final events = await loop(ch).run('反复盘点', const []).toList();
    expect(audit.where((e) => e.outcome != ToolAuditOutcome.budgetRefused),
        hasLength(30));
    expect(audit.where((e) => e.outcome == ToolAuditOutcome.budgetRefused),
        hasLength(5));
    expect(sysNotes(events).where((t) => t == kCallCapNote), hasLength(1));
    // 配对完整（孤立 tool_call 会被 API 400 拒收）：每个请求窗口里
    // assistant(tool_calls) 的每个 id 都有 tool 回执，反之亦然。
    // （newHistory 已被 _truncate 截到 20 条，35 条回执只能在 wire 上核。）
    expect(calls, hasLength(6));
    for (final msgs in calls) {
      final callIds = [
        for (final m in msgs)
          if (m['role'] == 'assistant' && m['tool_calls'] is List)
            for (final tc in (m['tool_calls'] as List).cast<Map<Object?, Object?>>())
              tc['id'] as String,
      ];
      final toolIds = [
        for (final m in msgs)
          if (m['role'] == 'tool') m['tool_call_id'] as String,
      ];
      expect(toolIds.toSet(), containsAll(callIds));
      expect(callIds.toSet(), containsAll(toolIds));
    }
    // 第 30 次调用是第五步的第 2 个；第 3～7 个被预算拒绝。
    String toolText(String id) => calls.last
        .firstWhere((m) => m['role'] == 'tool' && m['tool_call_id'] == id)['content'] as String;
    expect(toolText('s5_1'), isNot(contains('已达上限')));
    expect(toolText('s5_2'), isNot(contains('已达上限')));
    for (final id in ['s5_3', 's5_4', 's5_5', 's5_6', 's5_7']) {
      expect(toolText(id), contains('本轮工具调用已达上限'));
    }
  });

  test('M6：缩略图加载挂死不再挂住整轮', () async {
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c1', name: 'view_photos', arguments: '{"photo_ids":["p1"]}'),
      ]),
      resp(content: '看到了'),
    ]));
    final events = await loop(
      ch,
      attachTimeout: const Duration(milliseconds: 50),
      thumbDataUri: (_) => Completer<String?>().future,
    )
        .run('看看 p1', const [])
        .toList()
        .timeout(const Duration(seconds: 5));
    final done = events.whereType<LoopDone>().single;
    expect(done.interrupted, isFalse);
    expect(done.newHistory.where((m) => m['content'] is List), isEmpty,
        reason: '挂死的缩略图不进历史');
    expect(events.whereType<LoopTextDelta>().map((e) => e.text).join(), '看到了');
  });

  test('m14：写工具超时回执写明未落库', () async {
    final tool = AgentToolDef(
        'slow_write',
        '写但永不返回',
        {'type': 'object'},
        (a, d) => Completer<ToolOutcome>().future,
        risk: ToolRisk.mutate);
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [(id: 'c1', name: 'slow_write', arguments: '{}')]),
      resp(content: '好'),
    ]));
    final events = await loop(ch,
            defs: [tool], toolTimeout: const Duration(milliseconds: 50))
        .run('写一下', const [])
        .toList();
    final toolMsg = events
        .whereType<LoopDone>()
        .single
        .newHistory
        .firstWhere((m) => m['role'] == 'tool')['content'] as String;
    expect(toolMsg, contains('未落库'));
    expect(toolMsg, isNot(contains('可换参数或缩小范围重试')));
    expect(sysNotes(events), contains(kWriteTimeoutNotice('slow_write')));
    expect(sysNotes(events), isNot(contains(kToolTimeoutNotice('slow_write'))));
    expect(audit.single.outcome, ToolAuditOutcome.timeout);
  });
}
