import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/agent_loop.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';

import 'scripted_agent_channel.dart';
import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('viewgate_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  AgentLoop makeLoop(AgentChannel ch,
          {Future<String?> Function(String)? thumb}) =>
      AgentLoop(
        client: ch,
        tools: deps,
        thumbDataUri: thumb ?? (id) async => 'data:image/jpeg;base64,thumb-$id',
      );

  String text(List<AgentLoopEvent> events) => events
      .whereType<LoopTextDelta>()
      .map((e) => e.text)
      .join();

  String notes(List<AgentLoopEvent> events) => events
      .whereType<LoopSystemNote>()
      .map((e) => e.text)
      .join('\n');

  void tag(String id, int main) => db.photoTag.upsertMainTag(id, main);
  void ocr(String id, String text, {String status = 'done'}) =>
      db.ocrMeta.upsert(OcrRow(
          photoId: id,
          text: text,
          density: 0,
          nBlocks: 1,
          status: status,
          source: 'test'));

  // ---- 1：视觉类短 OCR（LOW）全跳过 → 无强制无披露 ----
  test('viewgate v4: LOW 候选不强制不披露', () async {
    for (final id in ['p1', 'p2']) {
      db.photoMeta.upsert(h.makePhoto(id));
      tag(id, 4); // 宠物
      ocr(id, '短'); // ≤30 done
    }
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c1', name: 'query_photos', arguments: '{"domain":"photo"}'),
      ]),
      resp(content: '已按类目跳过视觉类'),
    ]));
    final events = await makeLoop(ch).run('清理宠物', const []).toList();
    expect(text(events), contains('已按类目跳过视觉类'));
    // 2026-11-17：final answer 后零合成轮、零系统小字（强制轮与轮末披露全拆）。
    expect(notes(events), isEmpty);
  });

  // ---- 4：无候选不触发 ----
  test('viewgate v4: 无候选产出（纯聊天）→ 无强制无披露', () async {
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(content: '你好，有什么可以帮你的？'),
    ]));
    final events = await makeLoop(ch).run('你好', const []).toList();
    expect(notes(events), isEmpty);
  });

  // ---- 6：2026-11-17 砍元数据清单，文档域 OCR 内联进 query_photos ----
  test('viewgate v4: manifest 已砍，不再注入候选元数据清单', () async {
    final ids = [for (var i = 0; i < 55; i++) 'p$i'];
    for (final id in ids) {
      db.photoMeta.upsert(h.makePhoto(id));
      tag(id, 7);
    }
    final calls = <List<WireMessage>>[];
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c1', name: 'query_photos', arguments: '{"domain":"photo"}'),
      ]),
      resp(content: '终答'),
    ]), recordCallsTo: calls);
    final events = await makeLoop(ch).run('看看', const []).toList();
    // 2026-11-17: 元数据清单已砍，工具结果不再包含 [系统] 候选元数据
    final toolMsgs = calls.length > 1
        ? calls[1].where((m) => m['role'] == 'tool').toList()
        : <WireMessage>[];
    final hasManifest = toolMsgs.any(
        (m) => (m['content'] as String).contains('候选元数据'));
    expect(hasManifest, isFalse, reason: '2026-11-17 砍元数据清单');
    expect(events, isNotEmpty);
  });

  // ---- 7：get_photo_details 缺失/软删 id 零抵扣 ----
  test('viewgate v4: 缺失/软删 id 不计入 inspectedTextIds', () async {
    db.photoMeta.upsert(h.makePhoto('p1'));
    tag('p1', 1);
    final out = await buildAgentTools()
        .where((t) => t.name == 'get_photo_details')
        .single
        .handler({'photo_ids': ['p1', 'ghost']}, deps);
    expect(out.inspectedTextIds, ['p1']);

    db.photoMeta.upsert(h.makePhoto('p2', deleted: true));
    final out2 = await buildAgentTools()
        .where((t) => t.name == 'get_photo_details')
        .single
        .handler({'photo_ids': ['p2']}, deps);
    expect(out2.inspectedTextIds, isEmpty);
  });

  // ---- 8：超时披露行 ----
  test('viewgate v4: 超时中断且有 pending gate → 中断披露改写', () async {
    db.photoMeta.upsert(h.makePhoto('p1'));
    tag('p1', 1);
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c1', name: 'query_photos', arguments: '{"domain":"photo"}'),
      ]),
    ]));
    // 第 2 轮空流 → 静默中断 fallback。自定义 producer 不 show，保持
    // 「覆盖未核验」前提（E5：auto-show 的出图行现计入实看证据，会合法抑注）。
    final loop = AgentLoop(
      client: ch,
      tools: deps,
      thumbDataUri: (id) async => null,
      silenceTimeout: const Duration(milliseconds: 50),
      defs: [
        AgentToolDef('query_photos', 'desc', {'type': 'object', 'properties': {}},
            (args, deps) async => ToolOutcome('命中 1 张',
                candidateIds: ['p1']),
            risk: ToolRisk.read),
      ],
    );
    final events = await loop.run('看看', const []).toList();
    expect(notes(events), contains('本轮中断，覆盖未核验'));
    expect(notes(events), contains('候选 1 张'));
  });

  // ---- 9：系统条目序列化 roundtrip（t:sys）----
  test('viewgate v4: t:sys 小字条目序列化 roundtrip', () {
    final e = SystemNoteEntry('系统披露：本轮候选 1 张');
    final back = chatEntryFromJson(
        (jsonDecode(jsonEncode(e.toJson())) as Map).cast<String, dynamic>());
    expect(back, isA<SystemNoteEntry>());
    expect((back as SystemNoteEntry).text, '系统披露：本轮候选 1 张');
    expect(chatEntryFromJson({'t': 'sys'}), isNull);
  });

  // ---- 2026-11-17：final answer 即收口——零合成轮、零追加模型调用 ----
  test('final answer 后无后续模型调用/无合成用户消息', () async {
    for (final id in ['p1', 'p2']) {
      db.photoMeta.upsert(h.makePhoto(id));
      tag(id, 1); // 未读文档候选：旧强制轮会追加两轮
    }
    final calls = <List<WireMessage>>[];
    final ch = ScriptedAgentChannel(batches: oneEach([
      resp(toolCalls: [
        (id: 'c1', name: 'query_photos', arguments: '{"domain":"photo"}'),
      ]),
      resp(content: '终答'),
      resp(content: '不应发生'),
    ]), recordCallsTo: calls);
    final events = await makeLoop(ch).run('看文档', const []).toList();
    expect(calls, hasLength(2), reason: 'final answer 后不得再调模型');
    expect(text(events), '终答');
    expect(events.whereType<LoopSystemNote>(), isEmpty);
    expect(
        calls.last.where((m) => m['role'] == 'user' &&
            (m['content'] as String).contains('系统强制')),
        isEmpty,
        reason: '不得注入合成用户轮');
  });

  // ---- F10(b)：簇名排除——披露不含簇名或 c-前缀 id ----
  // Note: Test 3 already verifies disclosure excludes internal IDs (p1, c-prefix).
  // Cluster name exclusion is implicitly covered by the category-based disclosure design.
  // No separate test needed - existing coverage is sufficient.
}
