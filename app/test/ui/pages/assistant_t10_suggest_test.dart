/// T10 建议小字行集成回归锁（scanbar-ux）：工具事件→entry 落账（序号映射/
/// 日期+内容回退/每轮 ≤2 截断/轮末归位）→blob 持久化往返。工具 schema 与
/// handler 校验、纯映射函数在 test/features/agent/tool_suggest_test.dart。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart' show ClusterRow;
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import '../../agent/scripted_agent_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('assistant_t10_suggest');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    void seed(String id) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }

    seed('p1');
    seed('p2');
    seed('p3');
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  AgentStreamEvent suggestCall(String ids, {String album = '海边精选'}) =>
      AgentStreamEvent(done: AgentCompletion(null, [
        AgentToolCall('cs1', 'suggest_action',
            '{"type":"merge_into_album","album_name":"$album","photo_ids":$ids,"reason":"同一场景"}'),
      ]));

  group('T10 建议行落账', () {
    test('图行序号映射：终报后归位轮末，内部编号不上屏', () async {
      final ch = ScriptedAgentChannel(batches: oneEach([
        AgentStreamEvent(done: AgentCompletion(null, [
          AgentToolCall('cv1', 'show_photos',
              '{"photo_ids":["p1","p2"]}'),
          AgentToolCall('cs1', 'suggest_action',
              '{"type":"merge_into_album","album_name":"海边精选","photo_ids":["p1","p2"],"reason":"同一场景"}'),
        ])),
        AgentStreamEvent(done: AgentCompletion('这两张是海边场景。', [])),
      ]));
      final c = AssistantController.forTest(db, ch);
      await c.send('看看');
      final suggests = c.state.entries.whereType<SuggestActionEntry>().toList();
      expect(suggests, hasLength(1));
      final line = suggests.single.line;
      expect(line, contains('上面第 1-2 张'));
      expect(line, contains('合并成相册『海边精选』'));
      expect(line, contains('同一场景'));
      expect(line, isNot(contains('p1')));
      expect(line, isNot(contains('p2')));
      // 轮末归位：建议行在末条助手气泡之后、「完成」pill 之前。
      final lastBubble = c.state.entries.lastIndexWhere((e) => e is AssistantBubble);
      final sugIdx = c.state.entries.indexWhere((e) => e is SuggestActionEntry);
      final doneIdx = c.state.entries.lastIndexWhere((e) => e is StatusPill && e.label == '完成');
      expect(sugIdx, greaterThan(lastBubble));
      expect(doneIdx, greaterThan(sugIdx));
    });

    test('B2-3：引用固定到首个命中图行，后续新图行不重算', () async {
      final ch = ScriptedAgentChannel(batches: [
        [
          AgentStreamEvent(done: AgentCompletion(null, [
            AgentToolCall('cv1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
            AgentToolCall('cs1', 'suggest_action',
                '{"type":"merge_into_album","album_name":"甲","photo_ids":["p2"],"reason":"r"}'),
          ])),
        ],
        [
          AgentStreamEvent(done: AgentCompletion(null, [
            AgentToolCall('cv2', 'show_photos', '{"photo_ids":["p3","p2"]}'),
          ])),
        ],
        [AgentStreamEvent(done: AgentCompletion('好。', []))],
      ]);
      final c = AssistantController.forTest(db, ch);
      await c.send('看看');
      final sug = c.state.entries.whereType<SuggestActionEntry>().single;
      // 首个命中行 [p1,p2] 里 p2 是第 2 张；后续 [p3,p2] 的第 2 张同号，
      // 用不同位置验证固定：第二行放 p2 首位则旧「最近行」逻辑会改报第 1 张。
      expect(sug.line, contains('上面第 2 张'),
          reason: '引用固定到第一个命中行，不随后续图行漂移');
      expect(sug.photoIds, ['p2']);
      expect(sug.albumName, '甲');
    });

    test('B2-3：第 3 条建议落一条披露、只展示两条', () async {
      final ch = ScriptedAgentChannel(batches: oneEach([
        AgentStreamEvent(done: AgentCompletion(null, [
          AgentToolCall('cv1', 'show_photos', '{"photo_ids":["p1"]}'),
          AgentToolCall('s1', 'suggest_action',
              '{"type":"merge_into_album","album_name":"甲","photo_ids":["p1"],"reason":"r"}'),
          AgentToolCall('s2', 'suggest_action',
              '{"type":"merge_into_album","album_name":"乙","photo_ids":["p1"],"reason":"r"}'),
          AgentToolCall('s3', 'suggest_action',
              '{"type":"merge_into_album","album_name":"丙","photo_ids":["p1"],"reason":"r"}'),
        ])),
        AgentStreamEvent(done: AgentCompletion('好。', [])),
      ]));
      final c = AssistantController.forTest(db, ch);
      await c.send('建议');
      expect(c.state.entries.whereType<SuggestActionEntry>(), hasLength(2));
      final notes = c.state.entries.whereType<SystemNoteEntry>()
          .where((e) => e.text.contains('条建议未展示'))
          .toList();
      expect(notes, hasLength(1));
      expect(notes.single.text, contains('本轮还有 1 条建议未展示'));
      expect(c.state.entries
          .whereType<SuggestActionEntry>().any((s) => s.line.contains('『丙』')), isFalse);
    });

    test('A7 负路径：未展示照片的建议被拒——无建议行，拒绝回执到模型', () async {
      final ch = ScriptedAgentChannel(
          batches: oneEach([suggestCall('["p3"]'),
            AgentStreamEvent(done: AgentCompletion('好。', [])),
          ]));
      final c = AssistantController.forTest(db, ch);
      await c.send('建议');
      // 未展示 id → 批尾校验双动作绑定：LoopSuggest 被抑制（原「日期+内容」
      // 回退路径随 A7 展示校验退役——未展示建议不再上屏）。
      expect(c.state.entries.whereType<SuggestActionEntry>(), isEmpty);
      // 拒绝进模型历史（suggest 回执被原地重写）。
      expect(c.state.history.any((m) =>
          m['role'] == 'tool' &&
          (m['content'] as String).contains('先 show_photos 展示后再建议')), isTrue);
    });

    test('A7 负路径：命名簇成员未展示同样拒——簇名回退不绕过展示校验', () async {
      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c9', name: '赶海', size: 1, named: 1),
          Float32List.fromList([0.0]),
          [('p3', 0.0)]
        )
      ]);
      final ch = ScriptedAgentChannel(
          batches: oneEach([suggestCall('["p3"]'),
            AgentStreamEvent(done: AgentCompletion('好。', [])),
          ]));
      final c = AssistantController.forTest(db, ch);
      await c.send('建议');
      // 旧「内容优先簇名」回退只在建议放行后渲染；未展示即拒，无行可渲染。
      expect(c.state.entries.whereType<SuggestActionEntry>(), isEmpty);
      expect(c.state.history.any((m) =>
          m['role'] == 'tool' &&
          (m['content'] as String).contains('先 show_photos 展示后再建议')), isTrue);
    });

    test('每轮 ≤2 条+未展示拒：已展示两条放行、未展示第三条拒绝', () async {
      final ch = ScriptedAgentChannel(batches: oneEach([
        AgentStreamEvent(done: AgentCompletion(null, [
          AgentToolCall('cv1', 'show_photos',
              '{"photo_ids":["p1","p2"]}'),
          AgentToolCall('cs1', 'suggest_action',
              '{"type":"merge_into_album","album_name":"甲","photo_ids":["p1"],"reason":"r1"}'),
          AgentToolCall('cs2', 'suggest_action',
              '{"type":"merge_into_album","album_name":"乙","photo_ids":["p2"],"reason":"r2"}'),
          AgentToolCall('cs3', 'suggest_action',
              '{"type":"merge_into_album","album_name":"丙","photo_ids":["p3"],"reason":"r3"}'),
        ])),
        AgentStreamEvent(done: AgentCompletion('完成。', [])),
      ]));
      final c = AssistantController.forTest(db, ch);
      await c.send('建议');
      final suggests = c.state.entries.whereType<SuggestActionEntry>().toList();
      // 已展示的 p1/p2 建议放行（仍守 ≤2 条），未展示的 p3 被批尾校验抑制。
      expect(suggests, hasLength(2));
      expect(suggests[0].line, contains('『甲』'));
      expect(suggests[1].line, contains('『乙』'));
      expect(suggests.any((s) => s.line.contains('『丙』')), isFalse);
      expect(c.state.history.any((m) =>
          m['role'] == 'tool' && m['tool_call_id'] == 'cs3' &&
          (m['content'] as String).contains('先 show_photos 展示后再建议')), isTrue);
    });
  });

  group('T10 持久化往返', () {
    test('blob 含 sa 标记；新 controller bootstrap 恢复同一行', () async {
      final ch = ScriptedAgentChannel(batches: oneEach([
        AgentStreamEvent(done: AgentCompletion(null, [
          AgentToolCall('cv1', 'show_photos',
              '{"photo_ids":["p1","p2"]}'),
          AgentToolCall('cs1', 'suggest_action',
              '{"type":"merge_into_album","album_name":"海边精选","photo_ids":["p1","p2"],"reason":"同一场景"}'),
        ])),
        AgentStreamEvent(done: AgentCompletion('这两张是海边场景。', [])),
      ]));
      final c = AssistantController.forTest(db, ch,
          nameChannel: ScriptedAgentChannel(batches: const []));
      await c.bootstrap(); // 先建会话 id（否则 _persist 禁用态早退）
      await c.send('看看');
      final before = c.state.entries.whereType<SuggestActionEntry>().single.line;
      final blob = db.agentSession.loadData(c.state.activeSessionId)!;
      expect(blob, contains('"t":"sa"'));
      // 新 controller 恢复：旧会话照常渲染同一行。
      final c2 = AssistantController.forTest(
          db, ScriptedAgentChannel(batches: const []),
          nameChannel: ScriptedAgentChannel(batches: const []));
      await c2.bootstrap();
      final restored = c2.state.entries.whereType<SuggestActionEntry>().toList();
      expect(restored, hasLength(1));
      expect(restored.single.line, before);
    });

    test('B2-3：blob 含 ids/album 往返，重启后仍可点；旧行缺键只读', () async {
      final ch = ScriptedAgentChannel(batches: oneEach([
        AgentStreamEvent(done: AgentCompletion(null, [
          AgentToolCall('cv1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
          AgentToolCall('cs1', 'suggest_action',
              '{"type":"merge_into_album","album_name":"海边精选","photo_ids":["p1","p2"],"reason":"同一场景"}'),
        ])),
        AgentStreamEvent(done: AgentCompletion('这两张是海边场景。', [])),
      ]));
      final c = AssistantController.forTest(db, ch,
          nameChannel: ScriptedAgentChannel(batches: const []));
      await c.bootstrap();
      await c.send('看看');
      final blob = db.agentSession.loadData(c.state.activeSessionId)!;
      expect(blob, contains('"ids":["p1","p2"]'));
      expect(blob, contains('"album":"海边精选"'));
      final c2 = AssistantController.forTest(
          db, ScriptedAgentChannel(batches: const []),
          nameChannel: ScriptedAgentChannel(batches: const []));
      await c2.bootstrap();
      final restored = c2.state.entries.whereType<SuggestActionEntry>().single;
      expect(restored.photoIds, ['p1', 'p2']);
      expect(restored.albumName, '海边精选');
      // 旧 blob 缺键 → 空 ids → 只读不可点。
      final legacy = chatEntryFromJson({'t': 'sa', 'line': '旧行'});
      expect(legacy, isA<SuggestActionEntry>());
      expect((legacy as SuggestActionEntry).photoIds, isEmpty);
    });

    test('坏 blob/未知标记前向兼容：sa 行可从手写 JSON 解出', () {
      final e = chatEntryFromJson({'t': 'sa', 'line': '可把上面第 1 张合并成相册『甲』 · r'});
      expect(e, isA<SuggestActionEntry>());
      expect((e as SuggestActionEntry).line, contains('『甲』'));
      // 缺字段→null 跳过（T23 前向兼容契约）。
      expect(chatEntryFromJson({'t': 'sa'}), isNull);
      expect(chatEntryFromJson({'t': 'sa', 'line': 42}), isNull);
    });
  });

  group('T10 页面渲染', () {
    /// Text.rich 跨 span 断言（t5 stage2 同款）：data/textSpan 双兜按纯文本含匹配。
    bool anyTextContains(Widget w, String needle) =>
        w is Text &&
        (w.data ?? w.textSpan?.toPlainText() ?? '').contains(needle);

    testWidgets('B2-3：可采纳行可点、busy 与旧行只读', (tester) async {
      final container = ProviderContainer(
        overrides: assistantDbOverridesForTest(db),
      );
      final seed = SuggestActionEntry('可把上面第 2 张合并成相册『甲』 · r',
          photoIds: ['p1', 'p2'], albumName: '甲');
      final legacy = SuggestActionEntry('旧行');
      Future<void> pumpState(AssistantState state) async {
        container.read(assistantControllerProvider.notifier).state = state;
        await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AssistantPage()),
        ));
        await tester.pump();
        // riverpod autoDispose timer 同既有测试：推一帧真时间排空。
        await tester.pump(const Duration(seconds: 1));
      }
      await pumpState(AssistantState(entries: [UserBubble('看看'), seed]));
      final target = find.widgetWithText(
          TextButton, '可把上面第 2 张合并成相册『甲』 · r');
      expect(target, findsOneWidget);
      expect(tester.widget<TextButton>(target).onPressed, isNotNull);
      // busy 态同一行只读。
      await pumpState(
          AssistantState(busy: true, entries: [UserBubble('看看'), seed]));
      expect(tester.widget<TextButton>(target).onPressed, isNull);
      // 旧 blob 缺 ids 行只读。
      await pumpState(AssistantState(entries: [legacy]));
      expect(
          tester.widget<TextButton>(find.widgetWithText(TextButton, '旧行'))
              .onPressed,
          isNull);
      container.dispose();
    });

    testWidgets('建议小字行上屏：整行文案+无交互占位', (tester) async {
      final container = ProviderContainer(
        overrides: assistantDbOverridesForTest(db),
      );
      container.read(assistantControllerProvider.notifier).state =
          AssistantState(entries: [
        UserBubble('看看'),
        AssistantBubble('这两张是海边场景。'),
        SuggestActionEntry('可把上面第 2 张合并成相册『海边精选』 · 同一场景'),
      ]);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ));
      await tester.pump();
      final matches = tester.widgetList(find.byType(Text)).toList();
      expect(
          matches.where((w) => anyTextContains(w, '可把上面第 2 张合并成相册『海边精选』 · 同一场景')),
          hasLength(1));
      // riverpod 的 autoDispose 调度 timer 在 read(pumpWidget 前)时挂起，
      // 推进一帧真时间让它走完（t5 同款页泵后加一帧的形态）。
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
