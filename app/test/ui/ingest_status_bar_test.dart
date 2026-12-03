library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';

import '../helpers/db_kit.dart';

class _FakeIngest extends IngestController {
  _FakeIngest(this.initial);
  final IngestState initial;
  @override
  IngestState build() => initial;
}

class _FakePipeline extends PipelineController {
  _FakePipeline(this.initial);
  final PipelineState initial;
  @override
  PipelineState build() => initial;
}

class _FakeEnrich extends EnrichController {
  _FakeEnrich(this.initial);
  final EnrichState initial;
  @override
  EnrichState build() => initial;
}

/// enrich 运行态顶栏测试脚手架；`enrich` 为 null 时故意不 override，
/// 用于亲验默认 EnrichState(doneBase:0) 下「断点续跑中」不显示。
ProviderScope _pipelineBar(
  PipelineState pipeline, {
  (int, int)? prog = const (57, 547),
  EnrichState? enrich,
  IngestState ingest = const IngestState(phase: IngestPhase.idle),
}) =>
    ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(ingest)),
        pipelineControllerProvider.overrideWith(
            () => _FakePipeline(pipeline)),
        pipelineStageProgressProvider.overrideWith((ref) => prog),
        if (enrich != null)
          enrichControllerProvider.overrideWith(() => _FakeEnrich(enrich)),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    );

const _enrichRunning = PipelineState(
    phase: PipelinePhase.running, stage: 'enrich', pending: 3);

IngestState _st(int? n) =>
    IngestState(lastIncrementalCount: n);

/// C3：让空闲终态主行可见。2026-11-21 起 backlog 不再立主行；本组用例的
/// ScanResult 均带 unchanged>0（旧代码靠 pendingTodo=true 立行），新契约
/// 由 unchanged>0 自身立行，无需任何 DB 欠账或增量旗标。
Future<void> _pumpIdleResult(WidgetTester tester, ScanResult result) async {
  final state = IngestState(
      phase: IngestPhase.idle,
      hasLibrary: true,
      lastResult: result);
  final container = ProviderContainer(overrides: [
    ingestControllerProvider.overrideWith(() => _FakeIngest(state)),
  ]);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('增量收录后状态条显示「已收录 2 张新照片」', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => _FakeIngest(_st(2)))],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('已收录 2 张新照片'), findsOneWidget);
  });

  testWidgets('lastIncrementalCount 为 0/null 时无增量文案', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => _FakeIngest(_st(0)))],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('已收录'), findsNothing);
  });

  // T3b：顶栏 enrich 文案（已整理 X/Y 张）+ 断点续跑后缀显隐。
  testWidgets('enrich 顶栏显示「已整理 X/Y 张」且默认无断点续跑后缀',
      (tester) async {
    // 不 override enrichControllerProvider = 三处既有 widget override 的
    // 同样通道；默认 EnrichState(doneBase:0) 必须不显示后缀（默认绿亲验）。
    await tester.pumpWidget(_pipelineBar(_enrichRunning));
    await tester.pumpAndSettle();
    expect(find.text('智能整理中 · 第 2/12 步 · 智能识别 · 已整理 57/547 张'),
        findsOneWidget);
    expect(find.textContaining('断点续跑中'), findsNothing);
  });

  testWidgets('enrich doneBase>0：顶栏追加「断点续跑中」', (tester) async {
    await tester.pumpWidget(_pipelineBar(
      _enrichRunning,
      enrich: const EnrichState(doneBase: 6, totalAll: 547, done: 57),
    ));
    await tester.pumpAndSettle();
    expect(
        find.text('智能整理中 · 第 2/12 步 · 智能识别 · 已整理 57/547 张 · 断点续跑中'),
        findsOneWidget);
  });

  testWidgets('其他 stage 维持原样：数字无「已整理」、不显示断点续跑后缀',
      (tester) async {
    await tester.pumpWidget(_pipelineBar(
      const PipelineState(
          phase: PipelinePhase.running, stage: 'ocr', pending: 3),
      prog: const (5, 100),
      enrich: const EnrichState(doneBase: 6, totalAll: 100, done: 5),
    ));
    await tester.pumpAndSettle();
    expect(find.text('智能整理中 · 第 3/12 步 · 文字识别 5/100'), findsOneWidget);
    expect(find.textContaining('已整理'), findsNothing);
    expect(find.textContaining('断点续跑中'), findsNothing);
  });

  testWidgets('enrich 无进度（prog=null）：只有中文阶段名，不拼分数',
      (tester) async {
    await tester.pumpWidget(_pipelineBar(_enrichRunning, prog: null));
    await tester.pumpAndSettle();
    expect(find.text('智能整理中 · 第 2/12 步 · 智能识别'), findsOneWidget);
    expect(find.textContaining('已整理'), findsNothing);
  });

  // P4：摄入空闲且管线运行 → 显示管线进度行。
  testWidgets('摄入空闲且管线运行：显示「智能整理中」行与进度条', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(
            () => _FakeIngest(const IngestState(phase: IngestPhase.idle))),
        pipelineControllerProvider.overrideWith(
            () => _FakePipeline(const PipelineState(
                phase: PipelinePhase.running, stage: 'enrich', pending: 3))),
        pipelineStageProgressProvider.overrideWith((ref) => const (57, 547)),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('智能整理中'), findsOneWidget);
    expect(find.textContaining('智能识别'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  // T1：枚举期 total 未知 → 诚实文案；拿到首个进度后切 N/M。
  testWidgets('T1: 枚举期显示「正在读取相册清单…」，随后切「正在入库 N/M」',
      (tester) async {
    final ingest = IngestState(
        phase: IngestPhase.scanning, enumerating: true, hasLibrary: true);
    final notifier = _FakeIngest(ingest);
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => notifier)],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.text('正在读取相册清单…'), findsOneWidget);
    expect(find.textContaining('正在入库 0/0'), findsNothing);
    expect(find.text('取消'), findsOneWidget, reason: '枚举期取消入口必须仍在');
    // 不确定进度条（value=null）保持原样，不谎报 0%。
    final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator));
    expect(bar.value, isNull);

    notifier.state = const IngestState(
        phase: IngestPhase.scanning, done: 8, total: 100);
    await tester.pump();
    expect(find.textContaining('正在入库 8/100'), findsOneWidget);
    expect(find.textContaining('正在读取相册清单…'), findsNothing);
  });

  testWidgets('T1: 既有 scanning 快照（enumerating 默认 false）仍走 N/M 文案',
      (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 10, total: 100))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.textContaining('正在入库 10/100'), findsOneWidget);
    expect(find.textContaining('正在读取相册清单…'), findsNothing);
  });


  // B2r3 双轨可见性（替换原 find.textContaining on Text.data 的同义反复）：
  // 两轨必须是各自独立的 Text widget，且 360dp 带取消钮的真实宽度下两者
  // 同时存在于 widget 树——修前拼成一串塞进 Expanded Text(maxLines:1)，
  // reviewer TextPainter 探针实测第二轨被 ellipsis 全程吞掉（假可见）。
  testWidgets('B2r3: 360dp 带取消钮下双轨各自独立 Text 同屏可见', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // 360dp @3x
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 40, total: 100,
                streamEnqueued: 30, streamEnriched: 12))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    // 独立 Text：不再是一个被截断的拼串。
    expect(find.text('正在入库 40/100'), findsOneWidget,
        reason: '扫描轨须是独立 Text， pace 后缀在双轨态收起');
    expect(find.text('边扫边处理 12/30'), findsOneWidget,
        reason: '副轨须是独立 Text widget，不能埋在会被 ellipsis 吞掉的拼串里');
    expect(find.text('取消'), findsOneWidget,
        reason: '360dp 下取消钮始终在场——确认约束宽度真被压到');
    // 两者不能是「截断尾巴」关系：完整文案逐字匹配（find.text 非 textContaining）。
    final scanText = tester.widget<Text>(find.text('正在入库 40/100'));
    final enrichText = tester.widget<Text>(find.text('边扫边处理 12/30'));
    expect(scanText.data, '正在入库 40/100');
    expect(enrichText.data, '边扫边处理 12/30');
    expect(scanText.data, isNot(contains('边扫边处理')));
    expect(enrichText.data, isNot(contains('正在入库')));
  });

  testWidgets('B2r3: 队列排空 P==Q 时副轨仍独立可见', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // 360dp @3x
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 100, total: 100,
                streamEnqueued: 100, streamEnriched: 100))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.text('正在入库 100/100'), findsOneWidget);
    expect(find.text('边扫边处理 100/100'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
  });

  testWidgets('B2r3: 带速度后缀的 scanning 双轨不把副轨吞进拼串', (tester) async {
    // reviewer 测得 pace-active 拼串 ~570px，Expanded 仅 ~164dp——修前
    // 第二轨永不可见。现在 pace 后缀在双轨态收起，两轨仍为独立 Text。
    tester.view.physicalSize = const Size(1080, 2400); // 360dp @3x
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    // done>=8 + startedAt 在过去 → pace 非 null（真触发速度后缀分支）。
    final paceState = IngestState(
      phase: IngestPhase.scanning,
      done: 40,
      total: 100,
      startedAt: DateTime.now().subtract(const Duration(seconds: 10)),
      streamEnqueued: 30,
      streamEnriched: 12,
    );

    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(paceState)),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    // pace 真非 null：走「双轨态收起速度后缀」分支，扫描轨仍是短文案。
    expect(paceState.pace, isNotNull, reason: 'fixture 须真触发 pace 分支');
    expect(find.text('正在入库 40/100'), findsOneWidget,
        reason: '双轨态 pace 后缀收起，避免单轨 570px 撑爆');
    expect(find.text('边扫边处理 12/30'), findsOneWidget);
    expect(find.textContaining('张/秒'), findsNothing,
        reason: '双轨态不再把速度括注挤进扫描轨');
  });

  testWidgets('B2: 非 scanning / 无队列 → 单轨无第二行', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 10, total: 100))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.textContaining('边扫边处理'), findsNothing);
    expect(find.textContaining('正在入库 10/100'), findsOneWidget);
  });

  testWidgets('摄入进行中不显示管线行（避免双进度打架）', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 10, total: 100))),
        pipelineControllerProvider.overrideWith(
            () => _FakePipeline(const PipelineState(
                phase: PipelinePhase.running, stage: 'ocr', pending: 3))),
        pipelineStageProgressProvider.overrideWith((ref) => const (5, 100)),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.textContaining('智能整理中'), findsNothing);
  });

  // F4：hasLibrary 三态——null=查询中（收起）、false=空库（首扫）、true=非空库（收起+重扫）。
  testWidgets('F4: hasLibrary=null（查询中）→banner 收起', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() =>
            _FakeIngest(const IngestState(phase: IngestPhase.idle, hasLibrary: null))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('首次使用'), findsNothing);
    expect(find.text('扫描'), findsNothing);
  });

  testWidgets('F4: hasLibrary=true（非空库）→banner 收起不显示', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() =>
            _FakeIngest(const IngestState(phase: IngestPhase.idle, hasLibrary: true))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    // 非空库+空闲=整条收起（重扫入口在 AppBar，不在 status bar）。
    expect(find.textContaining('首次使用'), findsNothing);
    expect(find.text('重扫'), findsNothing);
    expect(find.text('扫描'), findsNothing);
  });

  testWidgets('F4: hasLibrary=false（空库）→首扫引导+「扫描」', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() =>
            _FakeIngest(const IngestState(phase: IngestPhase.idle, hasLibrary: false))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('首次使用请先全量扫描'), findsOneWidget);
    expect(find.text('扫描'), findsOneWidget);
  });

  testWidgets('F4: 既有 IngestState() 构造（无 hasLibrary）仍能编译', (tester) async {
    // 既有测试用 const IngestState(phase: ...) 不传 hasLibrary，默认 null。
    // 本测试验证默认值生效、不抛异常。
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(
            () => _FakeIngest(const IngestState(phase: IngestPhase.idle))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    // hasLibrary 默认 null → banner 收起（同 F4 第一条）。
    expect(find.textContaining('首次使用'), findsNothing);
  });

  // SC1：扫描取消——scanning 态含「取消」按钮。
  testWidgets('SC1: scanning 态横幅含「取消」按钮', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.scanning, done: 10, total: 100))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.text('取消'), findsOneWidget);
  });

  // SC1：cancelRequested 置位 → 变「正在取消…」且禁用。
  testWidgets('SC1: cancelRequested 后按钮变「正在取消…」且禁用', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(
                phase: IngestPhase.scanning,
                done: 10,
                total: 100,
                cancelRequested: true))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.text('正在取消…'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
    final btn = tester.widget<TextButton>(find.byType(TextButton));
    expect(btn.onPressed, isNull); // 禁用
  });

  // SC1：done 态无「取消」按钮。
  testWidgets('SC1: done 态无「取消」按钮', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(phase: IngestPhase.done, hasLibrary: true))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('取消'), findsNothing);
  });

  // S7（对抗审查 2026-11-10 → 对抗复审 F1/F2 2026-11-10）：三因处置指引
  // 114 字，在 360dp 真实手机宽度需 ~15 行——状态条任何 maxLines 帽都会
  // 裁掉它（复审探针实测：412dp 下 4 行仍差几个字才进到①）。故条内只留
  // 单行结论，全文进错误对话框。本测试在 360dp 表面跑，锁三件事：
  //   ① 条高恒 48dp（不因长文案撑高）
  //   ② 条内文案单行不裁剪成多行布局
  //   ③ 点开后对话框里三因与出口逐字可见
  testWidgets('S7: 360dp 真机宽度下条内单行 + 对话框承载三因全文',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // 360dp @3x
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    // 生产文案（控制器只给单行结论，指引全文在对话框）。
    const barText = '检测到 120 张照片在本机相册中已不存在，已暂停对账';
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(
          phase: IngestPhase.error,
          error: barText,
          hasLibrary: true,
          lastResult: ScanResult(
              processed: 100, skipped: 0, removed: 0,
              fused: true, fusedMissingCount: 120),
        ))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();

    // ① 条高固定 48dp：错的是「条内塞不下」这条路线，别再试图撑高。
    expect(tester.getSize(find.byType(IngestStatusBar)).height, 48.0,
        reason: '错误态条高恒 48dp，长指引不得撑高状态条');

    // ② 条内文本单行。
    final barTextWidget =
        tester.widget<Text>(find.text('扫描失败：$barText'));
    expect(barTextWidget.maxLines, 1);

    // ③ 打开对话框：三因 + 出口全文可见（RichText 逐字可查）。
    await tester.tap(find.text('确认已删除'));
    await tester.pumpAndSettle();
    expect(find.text('这些照片已经删除了吗？'), findsOneWidget);
    expect(find.textContaining('系统相册删除了这些照片'), findsOneWidget);
    expect(find.textContaining('存储权限被收回'), findsOneWidget);
    expect(find.textContaining('系统相册服务异常'), findsOneWidget);
    expect(find.textContaining('不可撤销'), findsOneWidget);
  });

  // S7 出口流程（对抗审查，2026-11-10）：点钮 → 二次确认对话框 →
  // 确认才调 startFullScan(forceAbsent: true)。此前只有 controller 层
  // 覆盖，本批最危险的新用户手势靠 code review 裸奔。
  testWidgets('S7: 点「确认已删除」→ 对话框 → 确认才带 forceAbsent 重扫',
      (tester) async {
    final fake = _RecordingIngest(IngestState(
      phase: IngestPhase.error,
      error: '熔断了',
      hasLibrary: true,
      lastResult: const ScanResult(
          processed: 100, skipped: 0, removed: 0,
          fused: true, fusedMissingCount: 120),
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => fake)],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('确认已删除'));
    await tester.pumpAndSettle();
    // 对话框出现，此时还没发起扫描（只是征询）。
    expect(find.text('这些照片已经删除了吗？'), findsOneWidget);
    expect(fake.forceAbsentCalls, isEmpty, reason: '弹框阶段不得直接执行');

    // 对话框里的确认钮（第二个「确认已删除」——页面上的那个还在）。
    await tester.tap(find.text('确认已删除').last);
    await tester.pumpAndSettle();
    expect(fake.forceAbsentCalls, [true],
        reason: '确认后必须以 forceAbsent: true 重扫，否则熔断再挡一次');
  });

  testWidgets('S7: 对话框点「取消」不发扫描', (tester) async {
    final fake = _RecordingIngest(IngestState(
      phase: IngestPhase.error,
      error: '熔断了',
      hasLibrary: true,
      lastResult: const ScanResult(
          processed: 100, skipped: 0, removed: 0,
          fused: true, fusedMissingCount: 120),
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => fake)],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('确认已删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(fake.forceAbsentCalls, isEmpty, reason: '取消=什么都不做');
  });

  // #277：扫描中「重扫」钮必须禁用——控制器对 startFullScan 静默 no-op，
  // 可点但无效=「 believed broken」的最差反馈。
  testWidgets('#277: scanning 态「重扫」禁用，「取消」仍可点', (tester) async {
    final fake = _RecordingIngest(const IngestState(
      phase: IngestPhase.scanning, done: 10, total: 100, hasLibrary: true,
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => fake)],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();

    final rescan = tester.widget<FilledButton>(
        find.ancestor(
            of: find.text('重扫'), matching: find.byType(FilledButton)));
    expect(rescan.onPressed, isNull, reason: '扫描中重扫是静默 no-op，必须禁用');
    // 取消钮独立可用（scan 中断的唯一出口）。
    expect(find.text('取消'), findsOneWidget);
  });

  // 2026-11-21：增量有新增时复用全量进度文案（「正在入库 X/Y」）。
  testWidgets('incremental: 有新增 → 显示「正在入库 X/Y」进度', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
            const IngestState(
                phase: IngestPhase.idle,
                syncing: true,
                done: 3,
                total: 8,
                hasLibrary: true))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('正在入库 3/8'), findsOneWidget);
    expect(find.text('扫描中（增量）'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  // 2026-11-21：忙碌态统一——syncing 虽写 phase=idle，控制器仍静默 no-op，
  // 状态条重扫钮必须禁用，不能出现「有活动但钮可点」的假反馈。
  testWidgets('忙碌：syncing + idle → 状态条重扫钮禁用', (tester) async {
    final fake = _RecordingIngest(const IngestState(
      phase: IngestPhase.idle, syncing: true, hasLibrary: true,
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => fake)],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();

    final rescan = tester.widget<FilledButton>(
        find.ancestor(
            of: find.text('重扫'), matching: find.byType(FilledButton)));
    expect(rescan.onPressed, isNull,
        reason: '增量同步中与全量扫描同等忙碌，重扫必须禁用');
    expect(fake.forceAbsentCalls, isEmpty);
  });

  // #413：done==total 时控制器给出 0 秒余量——「剩约0秒」与满进度条同屏
  // 闪烁；收掉余量段。
  testWidgets('#413: 剩余 0 秒不再显示「剩约0秒」', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
              phase: IngestPhase.scanning,
              done: 100,
              total: 100,
              startedAt: DateTime.now(),
              hasLibrary: true,
            ))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.textContaining('剩约0秒'), findsNothing,
        reason: '0 秒余量是相位切换前的假读数，不得上屏');
    expect(find.textContaining('正在入库 100/100'), findsOneWidget);
  });

  // #413：90s 边界不再「89秒→2分钟」跳变——<2 分钟保持秒读数。
  testWidgets('#413: 剩余约 110 秒显示秒而非「2分钟」', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
              phase: IngestPhase.scanning,
              done: 16,
              total: 124, // remain≈108s，执行开销 ±1s 内仍 <120s
              startedAt: DateTime.now()
                  .subtract(const Duration(seconds: 16)),
              hasLibrary: true,
            ))),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pump();
    expect(find.textContaining(RegExp(r'剩约1[01][0-9]秒')), findsOneWidget,
        reason: '<2 分钟读秒（110±5s），不跳「2分钟」');
    expect(find.textContaining('剩约2分钟'), findsNothing);
  });

  // #94：非熔断失败也必须有全文出口——原始异常单行截断读不到。
  testWidgets('#94: 失败态给「详情」钮，对话框完整展示错误', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _RecordingIngest(
              const IngestState(
                  phase: IngestPhase.error, error: 'FileSystemException: boom'),
            )),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.text('扫描失败详情'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('FileSystemException')),
        findsOneWidget,
        reason: '完整原始错误在对话框内可读');

    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('扫描失败详情'), findsNothing);
  });

  // S15：状态条不显示英文异常原文，单行与「详情」出口保持。
  testWidgets('S15: 异常文案类别化，单行截断+详情出口不变', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ingestControllerProvider.overrideWith(() => _FakeIngest(
              const IngestState(
                  phase: IngestPhase.error, error: 'FileSystemException: boom'),
            )),
      ],
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();

    final text = tester.widget<Text>(find.text('扫描失败：照片文件暂不可读'));
    expect(text.maxLines, 1);
    expect(find.textContaining('FileSystemException'), findsNothing);
    expect(find.text('详情'), findsOneWidget);
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.textContaining('FileSystemException'), findsOneWidget,
        reason: '原文只在详情对话框保留');
  });

  // C3：重扫跳过披露——终态读 lastResult.unchanged，诚实告诉用户
  // 「更新 X 张、未变化 Y 张跳过」，不再把整库跳过误报成「已入库 0 张」。
  // C3（fix round 1）：主诉场景 processed=0 / unchanged=2577 必须让跳过计数
  // 出现在文案前半——旧顺序把它放尾部，360dp 下被 ellipsis 吞光（假可见）。
  testWidgets('C3: unchanged>0 终态显示「未变化 Y 张跳过，更新 X 张」',
      (tester) async {
    await _pumpIdleResult(tester, const ScanResult(
      processed: 0, skipped: 0, removed: 0, unchanged: 2577,
    ));
    expect(find.text('未变化 2577 张跳过，更新 0 张'), findsOneWidget);
    expect(find.textContaining('已入库'), findsNothing);
  });

  // T3r2（设备实证披露不可见修复）：真机全量已入库库、hasLibrary=true、
  // 无中断/取消旗标——mainRowVisible 全假会整条收起；unchanged>0 必须
  // 单独立起主行，让跳过计数真正上屏。
  testWidgets('T3r2: idle+hasLibrary+unchanged>0 → 披露行可见且按钮=重扫',
      (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
            phase: IngestPhase.idle,
            hasLibrary: true,
            lastResult: const ScanResult(
                processed: 0, skipped: 0, removed: 0, unchanged: 2590),
          ))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('未变化 2590 张跳过，更新 0 张'), findsOneWidget,
        reason: '全库未变化的重扫后跳过计数必须上屏，不能被整条收起吞掉');
    expect(find.text('重扫'), findsOneWidget,
        reason: '本会话重扫完成只留「重扫」，不得读成未完成的「继续扫描」');
    expect(find.text('继续扫描'), findsNothing);
  });

  // T3r2 负向回归：lastResult=null / unchanged=0 且其余空闲 → 整条仍收起，
  // 锁住 R2-4「空闲不挂调试 HUD」的既有契约（披露只在会话重扫后出现）。
  testWidgets('T3r2: idle+hasLibrary+无 unchanged → 主行收起（R2-4 不回退）',
      (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
            phase: IngestPhase.idle,
            hasLibrary: true,
          ))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('已入库 0 张'), findsNothing);
    expect(find.textContaining('未变化'), findsNothing);
    expect(find.byIcon(Icons.refresh), findsNothing,
        reason: '整条收起时重扫入口在 AppBar，不应出现在状态条');
  });

  // T3r2 优先级：cancelled=true 且 unchanged>0 → 取消横幅文案胜出，
  // 披露不得与「扫描已取消」抢占文案（文本选择链 cancelled 在前）。
  testWidgets('T3r2: cancelled+unchanged>0 → 取消横幅优先，披露文案不出现',
      (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
            phase: IngestPhase.idle,
            hasLibrary: true,
            lastResult: const ScanResult(
                processed: 0, skipped: 0, removed: 0, unchanged: 2590,
                cancelled: true),
          ))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('扫描已取消，库可能不完整'), findsOneWidget);
    expect(find.textContaining('未变化'), findsNothing);
  });

  testWidgets('C3: 360dp 主诉场景跳过计数在可见前缀内（非 ellipsis 假可见）',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // 360dp @3x
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await _pumpIdleResult(tester, const ScanResult(
      processed: 0, skipped: 0, removed: 0, unchanged: 2577,
    ));
    final textWidget = tester.widget<Text>(
        find.text('未变化 2577 张跳过，更新 0 张'));
    final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
        find.text('未变化 2577 张跳过，更新 0 张'));

    // 可用宽=360 - 2*16(padding) - 28(icon) - 12(gap) - 重扫钮宽 - gap；
    // intrinsic 全串超宽是设计已知，关键断言=前缀「未变化 2577 张跳过」
    // 的全部字形都落在 ellipsis 之前。用与 widget 同 style 的 TextPainter
    // 测前缀宽度，与渲染对象实际 maxWidth 对拍（真实 360dp 布局宽度）。
    final style = textWidget.style ?? const TextStyle();
    final prefix = '未变化 2577 张跳过';
    double textWidth(String s) {
      final painter = TextPainter(
        text: TextSpan(text: s, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout();
      final w = painter.width;
      painter.dispose();
      return w;
    }

    final maxWidth = paragraph.constraints.maxWidth;
    expect(maxWidth, lessThan(250), reason: '确认 360dp 真宽度被压缩（较宽松桌面基线 <267）');
    expect(textWidth(prefix), lessThan(maxWidth),
        reason: '主诉数字必须在可见前缀内：backlog 常驻 CTA 移除后按钮为「重扫」，'
            '但「未变化 N 张跳过」仍须在 ellipsis 之前');
    // 修前整串 intrinsic≈384.75dp > 183.6dp，确认测试数字真触发裁剪边界。
    expect(textWidth(textWidget.data!), greaterThan(maxWidth),
        reason: '整串必须超出可用宽——否则 360dp 断言无意义');
    // 渲染对象里文字即 widget.data：前缀在头部，先于任何省略号。
    expect(paragraph.text.toPlainText(), textWidget.data);
    expect(textWidget.data!.startsWith(prefix), isTrue);
  });

  testWidgets('C3: 空闲无本会话结果 → 不谎报「已入库 X 张」', (tester) async {
    await _pumpIdleResult(tester, const ScanResult(
      processed: 42, skipped: 1, removed: 0, unchanged: 2,
    ));
    expect(find.text('未变化 2 张跳过，更新 42 张'), findsOneWidget);
    expect(find.text('已入库 42 张'), findsNothing);
  });

  testWidgets('C3: 空库/空结果不因 unchanged 字段露跳过文案', (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _FakeIngest(IngestState(
            phase: IngestPhase.idle,
            hasLibrary: false,
            lastResult: const ScanResult(
                processed: 0, skipped: 0, removed: 0, unchanged: 9),
          ))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('首次使用请先全量扫描'), findsOneWidget);
    expect(find.textContaining('未变化'), findsNothing);
  });

  // R2-4：主行与管线行拆谓词——管线独占可见时主行整块收缩，
  // 「已入库 0 张」过期句不再占一整行。
  testWidgets('R2-4: 管线独占可见 → 有「智能整理中」无「已入库」', (tester) async {
    await tester.pumpWidget(_pipelineBar(_enrichRunning));
    await tester.pumpAndSettle();
    expect(find.textContaining('智能整理中'), findsOneWidget);
    expect(find.textContaining('已入库'), findsNothing);
    expect(find.textContaining('首次使用'), findsNothing);
  });

  // R2-4：增量收录>0 时主行与管线行并存（收窄只作用于管线独占时）。
  testWidgets('R2-4: 增量收录 5 张 + 管线运行 → 主行管线行并存', (tester) async {
    await tester.pumpWidget(_pipelineBar(
      _enrichRunning,
      ingest: const IngestState(
          phase: IngestPhase.idle, lastIncrementalCount: 5),
    ));
    await tester.pumpAndSettle();
    expect(find.text('已收录 5 张新照片'), findsOneWidget);
    expect(find.textContaining('智能整理中'), findsOneWidget);
  });

  // R2-4：管线结束（done）且摄入空闲 → 整条收起。
  testWidgets('R2-4: 管线转 done → 整条收起', (tester) async {
    await tester.pumpWidget(_pipelineBar(
      const PipelineState(phase: PipelinePhase.idle),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('智能整理中'), findsNothing);
    expect(find.textContaining('已入库'), findsNothing);
    expect(find.textContaining('首次使用'), findsNothing);
  });

  for (final phase in [IngestPhase.done, IngestPhase.error]) {
    testWidgets('#78：$phase 相位仍显示管线进度行', (tester) async {
      await tester.pumpWidget(_pipelineBar(
        _enrichRunning,
        ingest: IngestState(phase: phase, hasLibrary: true),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('智能整理中'), findsOneWidget);
      expect(find.textContaining('智能识别'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });
  }

  // S15：图行每格读屏标签按展示序号（非真实 id）给出，点击语义保留。
  testWidgets('S15: 图行每格有第 N 张照片的按钮语义', (tester) async {
    final db = tempDb();
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(testPhotoMeta('tile$i'));
    }
    var tapped = -1;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ImagesRowWidget(
          photoIds: const ['tile1', 'tile2', 'tile3'],
          db: db,
          onTap: (_, _, index) => tapped = index,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    for (var i = 1; i <= 3; i++) {
      expect(find.bySemanticsLabel('第 $i 张照片，点击查看'), findsOneWidget,
          reason: '读屏按展示序号逐格播报');
    }
    await tester.tap(find.byType(GestureDetector).last);
    expect(tapped, 2);
  });
}

/// 记录 startFullScan 的 forceAbsent 实参，并保持 state 不被真实扫描改写。
class _RecordingIngest extends IngestController {
  _RecordingIngest(this.initial);
  final IngestState initial;
  final List<bool> forceAbsentCalls = [];

  @override
  IngestState build() => initial;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {
    forceAbsentCalls.add(forceAbsent);
  }
}
