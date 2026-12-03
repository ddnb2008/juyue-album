/// T5 stage2 折叠回归锁（2026-11-15 scanbar-ux 批，P10 规格；A1/A2/A6
/// 终版修订——adjudication.md §七）：完成轮次的中间条目（pill/图行/末条
/// 助手气泡之前的中间气泡）折叠进摘要行，但轮内最后一个 ImagesRow 永远
/// 豁免（终答正文引用的图行留在屏上）；末条助手气泡、其后条目、卡片恒
/// 展开；busy 在飞末轮永不折叠；页级 expandedTurns 切会话一律复位折叠。
/// 摘要行四象限对称措辞：各子句仅在其计数 >0 时出现。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/agent_session_dao.dart' show AgentSessionRow;
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../agent/scripted_agent_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('assistant_t5_stage2');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  /// 标准完成轮次：末条助手气泡前有 2 pill + 1 中间气泡 + 1 图行（2 张）。
  /// [withCard] 在末条气泡前插一张卡（恒展开契约的验证点）；
  /// [withPost] 在末条气泡后补一条「完成」pill（气泡后条目恒展开）。
  /// A1 修订：该图行是轮内最后一个 ImagesRow → 永远豁免不折（imgs=0）。
  List<ChatEntry> turnFixture({bool withCard = false, bool withPost = false}) =>
      [
        UserBubble('帮我找找上个月的风景照'),
        StatusPill('正在思考…'),
        AssistantBubble('我先定位一下时间范围。'),
        StatusPill('查询中', step: 1, elapsedSec: 3),
        ImagesRow(['p1', 'p2']),
        if (withCard)
          ConfirmCard(
              const CleanupProposal(['id1', 'id2'], '测试理由'),
              CardPhase.pending),
        AssistantBubble('找到了，共 2 张，已展示。'),
        if (withPost) StatusPill('完成'),
      ];

  Future<ProviderContainer> pumpPage(WidgetTester tester,
      {List<ChatEntry>? entries, bool busy = false}) async {
    final container = ProviderContainer(
      overrides: assistantDbOverridesForTest(db),
    );
    if (entries != null) {
      container.read(assistantControllerProvider.notifier).state =
          AssistantState(entries: entries, busy: busy);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    return container;
  }

  /// 摘要行断言用：Text.rich 跨 span，data/textSpan 都要兜（按纯文本含匹配）。
  Finder summaryRow(String needle) => find.byWidgetPredicate((w) =>
      w is Text && (w.data ?? w.textSpan?.toPlainText() ?? '').contains(needle));

  /// 折叠行读屏标签断言：Semantics(button:true,label:展开/收起本轮过程)。
  void expectFoldSemantics(WidgetTester tester, String label) {
    final sem = tester.widget<Semantics>(find.byWidgetPredicate((w) =>
        w is Semantics && w.properties.label == label && w.properties.button == true));
    expect(sem.properties.label, label);
    expect(sem.properties.button, isTrue);
  }

  group('T5-5d 轮次折叠（A1 末图行豁免 + A2 四象限措辞）', () {
    testWidgets('完成轮次默认折叠：末图行豁免上屏、其余中间条目隐藏、终报在',
        (tester) async {
      await pumpPage(tester, entries: turnFixture());

      // 摘要行：pill 计 2、图行是末行豁免 → imgs=0 → 仅步数子句（A2 象限二）
      expect(summaryRow('过程 2 条'), findsOneWidget);
      expect(summaryRow('展开过程 ▸'), findsOneWidget);
      // 读屏：折叠行带 button 语义与展开标签。
      expectFoldSemantics(tester, '展开本轮过程');
      // 折叠组（pill/中间气泡）不上屏；末图行豁免恒上屏（A1）
      expect(find.text('我先定位一下时间范围。'), findsNothing);
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      // 恒展开面：用户气泡 + 末条助手气泡（终报）
      expect(find.text('帮我找找上个月的风景照'), findsOneWidget);
      expect(find.text('找到了，共 2 张，已展示。'), findsOneWidget);
    });

    testWidgets('点按摘要行展开全量、再点收起（末图行收起后仍豁免在屏）',
        (tester) async {
      // 展开后条目变多，矮视口下懒构建可能不物化屏外行——加高测试面。
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pumpPage(tester, entries: turnFixture());

      await tester.tap(summaryRow('过程 2 条'));
      await tester.pump(const Duration(milliseconds: 50));
      // 图行首帧物化时 appDatabaseProvider（Future.value 懒供体）当帧
      // valueOrNull=null 走兜底文案，次帧 AsyncData 落位——补一拍。
      await tester.pump(const Duration(milliseconds: 50));

      // 展开：中间气泡与图行回屏，箭头翻向 ▾
      expect(find.text('我先定位一下时间范围。'), findsOneWidget);
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(summaryRow('收起 ▾'), findsOneWidget);
      // 读屏：展开态标签翻为收起。
      expectFoldSemantics(tester, '收起本轮过程');

      await tester.tap(summaryRow('过程 2 条'));
      await tester.pump(const Duration(milliseconds: 50));

      // 收起：中间条目回折，但末图行仍豁免在屏（A1 统一规则）
      expect(find.text('我先定位一下时间范围。'), findsNothing);
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(summaryRow('展开过程 ▸'), findsOneWidget);
    });

    testWidgets('busy 在飞末轮永不折叠：全条目直渲染、无摘要行', (tester) async {
      await pumpPage(tester, entries: turnFixture(), busy: true);

      expect(summaryRow('过程 '), findsNothing);
      // 中间条目全部在屏（busy 中 step pill 也按既有契约直渲染）
      expect(find.text('我先定位一下时间范围。'), findsOneWidget);
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(find.text('找到了，共 2 张，已展示。'), findsOneWidget);
    });

    testWidgets('busy 在飞末轮：历史折叠行可点、在飞条目仍全量直渲染且不受展开态影响',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      // 两轮：轮 0 已完成可折；轮 1 busy 在飞恒直渲染。
      await pumpPage(tester, busy: true, entries: [
        UserBubble('上一轮提问'),
        StatusPill('正在思考…'),
        AssistantBubble('上一轮中间答复。'),
        ImagesRow(['a1', 'a2', 'a3']), // 被折：摘要须报真数 3
        AssistantBubble('中途答复。'),
        ImagesRow(['a4']), // 末图行豁免，恒在屏
        AssistantBubble('上一轮终答。'),
        UserBubble('本轮提问'),
        StatusPill('正在思考…'),
        AssistantBubble('本轮中间答复。'),
        ImagesRow(['b1']),
        AssistantBubble('本轮终答。'),
      ]);

      // 历史轮 0 摘要含真数「展开剩余 3 张」，在飞轮 1 无摘要行。
      expect(summaryRow('展开剩余 3 张'), findsOneWidget);
      expect(find.text('上一轮中间答复。'), findsNothing);
      // 在飞轮没有自己的摘要行（结构守卫），其条目全部走直渲染路径。
      Finder busyFoldRow() => find.byWidgetPredicate((w) {
            if (w is! Text) return false;
            final t = w.data ?? w.textSpan?.toPlainText() ?? '';
            return t.contains('本轮') && (t.contains('▸') || t.contains('▾'));
          });
      expect(busyFoldRow(), findsNothing);

      // 点开历史轮：只有历史条目回屏，在飞轮条目不消失、不重复。
      await tester.tap(summaryRow('展开剩余 3 张'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('上一轮中间答复。'), findsOneWidget);
      expect(summaryRow('收起 ▾'), findsOneWidget);
      // 展开历史轮后仍无在飞轮摘要行（守卫不随展开态翻转）。
      expect(busyFoldRow(), findsNothing);
      // 历史轮末图行豁免 + 展开后首图行 + 在飞轮末图行，共 3 条构建出的图行。
      expect(find.byType(ImagesRowWidget), findsNWidgets(3));

      // 再点收起：历史回折、在飞轮仍全量在屏。
      await tester.tap(summaryRow('收起 ▾'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('上一轮中间答复。'), findsNothing);
      expect(busyFoldRow(), findsNothing);
      expect(summaryRow('展开剩余 3 张'), findsOneWidget);
    });

    testWidgets('折叠态下终报与其后条目可见（「完成」pill 在末条气泡后）',
        (tester) async {
      await pumpPage(tester, entries: turnFixture(withPost: true));

      expect(summaryRow('过程 2 条'), findsOneWidget);
      expect(summaryRow('展开过程 ▸'), findsOneWidget);
      // 末条助手气泡及其后条目不折
      expect(find.text('找到了，共 2 张，已展示。'), findsOneWidget);
      expect(find.text('完成'), findsOneWidget);
      // 折叠组照旧隐藏
      expect(find.text('我先定位一下时间范围。'), findsNothing);
    });

    testWidgets('卡片永不折叠：末条气泡前的确认卡在折叠态仍上屏', (tester) async {
      // 末图行豁免后直渲染内容变高，矮视口会懒裁掉末条气泡——加高测试面。
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pumpPage(tester, entries: turnFixture(withCard: true));

      // 折叠生效（中间气泡隐藏）但卡面直渲染
      expect(find.text('我先定位一下时间范围。'), findsNothing);
      expect(find.text('理由：测试理由'), findsOneWidget);
      expect(find.text('找到了，共 2 张，已展示。'), findsOneWidget);
    });

    testWidgets('无气泡残留轮：末图行豁免（统一规则，foldEnd=轮末同样生效）',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pumpPage(tester, entries: [
        UserBubble('中途断掉的提问'),
        StatusPill('正在思考…'),
        ImagesRow(['p1']),
      ]);

      // 末（唯一）图行豁免直渲染；摘要只计被折 pill（A1+A2：仅步数子句）
      expect(summaryRow('过程 1 条'), findsOneWidget);
      expect(summaryRow('展开过程 ▸'), findsOneWidget);
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(find.text('中途断掉的提问'), findsOneWidget);

      // 展开后其余被折条目回屏
      await tester.tap(summaryRow('过程 1 条'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ImagesRowWidget), findsOneWidget);
    });

    testWidgets('多图行轮次：仅末图行展开，摘要只计被折图行', (tester) async {
      await pumpPage(tester, entries: [
        UserBubble('找两张看看'),
        StatusPill('正在思考…'),
        ImagesRow(['p1', 'p2']),
        AssistantBubble('先看这两个。'),
        ImagesRow(['p3', 'p4', 'p5']),
        AssistantBubble('最终答案：共 5 张。'),
      ]);

      // 仅末图行（p3-p5）在屏，且确实是末图行本体
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(
          tester
              .widget<ImagesRowWidget>(find.byType(ImagesRowWidget))
              .photoIds,
          equals(['p3', 'p4', 'p5']));
      // 摘要只计被折图行（p1,p2）+ 被折 pill（双正象限）
      expect(summaryRow('过程 1 条 · 展示 2 张'), findsOneWidget);
      // 中间气泡照折、终答在屏
      expect(find.text('先看这两个。'), findsNothing);
      expect(find.text('最终答案：共 5 张。'), findsOneWidget);
    });

    testWidgets('A6 切会话展开态复位：A 展开轮 0，切 B 后 B 轮 0 渲染折叠',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      // B 会话落库（blob 带一个可折轮次）
      final blobB = jsonEncode({
        'entries': [
          {'t': 'u', 'text': 'B 会话的提问'},
          {'t': 's', 'label': 'B 思考中'},
          {'t': 'a', 'text': 'B 会话终答。'},
        ],
        'history': <Object?>[],
      });
      db.agentSession.save(AgentSessionRow(
          id: 'sess-b', title: 'B', createdAt: 0, updatedAt: 2, data: blobB));
      final container = await pumpPage(tester, entries: turnFixture());
      final notifier = container.read(assistantControllerProvider.notifier);

      // A 轮 0 展开（中间气泡上屏）
      await tester.tap(summaryRow('过程 2 条'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('我先定位一下时间范围。'), findsOneWidget);

      // 切到 B：activeSessionId 变化 → 页级 _expandedTurns 复位
      notifier.switchSession('sess-b');
      await tester.pump(const Duration(milliseconds: 50));

      // B 轮 0 渲染折叠：摘要行在、B 的中间 pill 不上屏
      // （若复位缺失，_expandedTurns={0} 会让 B 轮 0 直接展开）
      expect(summaryRow('过程 1 条'), findsOneWidget);
      expect(find.text('B 思考中'), findsNothing);
      expect(find.text('B 会话终答。'), findsOneWidget);
    });

    testWidgets('A2 真 send→LoopDone 集成：生产摘要无步数子句，仅末图行展开',
        (tester) async {
      // 两轮 show_photos（不同 ids → 两条 ImagesRow，images_row_test 先例）
      // + 终答批次；LoopDone 先删轮 pill 再落账 → 生产 pills=0 是真相。
      final ch = ScriptedAgentChannel(batches: [
        [
          AgentStreamEvent(
              done: AgentCompletion('', [
            AgentToolCall('tc1', 'show_photos', '{"photo_ids":["p1","p2"]}'),
          ]))
        ],
        [
          AgentStreamEvent(
              done: AgentCompletion('', [
            AgentToolCall('tc2', 'show_photos', '{"photo_ids":["p3","p4"]}'),
          ]))
        ],
        [AgentStreamEvent(done: AgentCompletion('共 4 张，已展示。', []))],
      ]);
      final controller = AssistantController.forTest(db, ch,
          nameChannel: ScriptedAgentChannel.single([
            AgentStreamEvent(done: AgentCompletion('照片查询', []))
          ]));
      final container = ProviderContainer(overrides: [
        assistantControllerProvider.overrideWith((ref) => controller),
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);
      // show_photos 有 id 存在性校验（_validatedIds）：库里无 p1..p4 会
      // 空集早退、LoopViewed 不发、图行不出——先落 4 行照片。
      for (final id in ['p1', 'p2', 'p3', 'p4']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 's-$id',
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: DateTime(2026, 7, 16)));
      }
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AssistantPage()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final notifier = container.read(assistantControllerProvider.notifier);
      // 真链跑在 runAsync 实时区：agent_loop 的 streamChat
      // .timeout(silenceTimeout) 在 fake_async 区会毒化后续 await（2026-11-15
      // 实测锚：Stream.timeout + FakeAsync = 后续 await 永挂）——本测试是
      // 该组合下的既有接线，runAsync 是 flutter_test 的官方实时舱。
      await tester.runAsync(() async {
        await notifier.send('找照片');
        // B3-12：等 fire-and-forget 命名在真实时区完成（云端桩同步返回）。
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(container.read(assistantControllerProvider).busy, isFalse);

      // 生产形态锁①：LoopDone 后轮内 pill 全删（_dropTurnPills）→
      // 摘要恒无步数子句；entries 恰为 [UserBubble, ImagesRow×2, 终答, 完成]
      expect(
          container
              .read(assistantControllerProvider)
              .entries
              .map((e) => e.runtimeType)
              .toList(),
          equals([
            UserBubble,
            ImagesRow,
            ImagesRow,
            AssistantBubble,
            StatusPill,
          ]));
      // 生产形态锁②：摘要仅图子句「展示 2 张」（首图行被折、末图行豁免）
      expect(summaryRow('过程 '), findsNothing);
      expect(summaryRow('展示 2 张'), findsOneWidget);
      // 仅末图行在屏，且是末图行本体（p3,p4）
      expect(find.byType(ImagesRowWidget), findsOneWidget);
      expect(
          tester
              .widget<ImagesRowWidget>(find.byType(ImagesRowWidget))
              .photoIds,
          equals(['p3', 'p4']));
      // 终答在屏
      expect(find.text('共 4 张，已展示。'), findsOneWidget);
    });
  });
}
