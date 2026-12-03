// Plan C T2（D6 证据先行 + R11 附采样判据）：健康云档 vectorize todo=0 的
// 「零工作阶段不闪现」帧级证据与回归锚。
//
// 被测机制（pipeline_controller.dart 云档 lane）：`_beginStage('vectorize')`
// 与 `_beginStage('dedup2')` 之间唯一的挂起点是 vectorize 控制器的
// start()。真控制器 todo=0 路径（vectorize_controller.dart）= await 已热
// 的 appDatabaseProvider.future + 同步 DB 查询 + tongyi_embedding.embedAll
// 零 todo 早返（早返在任何 await 之前）——全为 microtask，无事件轮挂起
// ⇒ 两次 stage 写点之间不存在事件轮，vSync 帧回调不可能插在中间渲染
// 「生成视觉向量」。
//
// 证据分三层（widget 全车道 testWidgets 不可行：dedup1/2 的 compute()
// isolate 结果在 FakeAsync 区永不送达——详见任务报告；按计划 T1 同款
// 「provider 链不可行→退化为源码锁+离线实测」先例处理）：
// ① 真车道事件轮探针（plain test，真 isolate/真事件循环）：真实
//    runIfNeeded 全车道跑通（vectorize=真控制器 todo=0 零网络），在
//    vectorize 写点挂 Timer(Duration.zero) 探针——探针只在事件轮出现时
//    触发；dedup2 写点时探针未触发 = 两写点之间零事件轮 = 帧不可渲染。
// ② 帧级采样锚（testWidgets，R11 附判据）：find.textContaining + running
//    相位前置 + pipelineStageProgressProvider override；enrich 段 40ms 假
//    挂起复现真实跨帧（采样通道活性自证），生产同款 await 链的窗口
//    N==0；反事实对照（窗口注入 30ms 挂起）N≥1 必被检出（锚有牙）。
// ③ 源码锁：窗口内恰一个 await（=vectorize start）、_beginStage 全同步、
//    真控制器 start() 的 await 面、embedAll 零 todo 早返先于一切 await。
//
// 若未来在 vectorize 窗口插入真挂起（真 I/O/timer/新 await），①③ 同时
// 变红——按计划 T2(b) N≥1 分支走 fail-open 守卫，勿删锚凑绿。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show
        appDatabaseProvider,
        IngestController,
        IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:juyue_album/ui/widgets/pipeline_banner.dart';

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      <String>[];
}

/// vectorize todo=0 忠实 fake：与真控制器同款 await 链（首行 await
/// appDatabaseProvider.future；DB 已热 ⇒ 残余仅 microtask），其后零工作。
class _VectorizeZeroTodo extends VectorizeController {
  int startCalls = 0;
  @override
  Future<void> start() async {
    startCalls++;
    await ref.read(appDatabaseProvider.future);
  }
}

/// 反事实对照：vectorize 窗口注入 30ms 真挂起（假设回归形态），采样器
/// 必须检出可见帧。
class _VectorizeDwell extends _VectorizeZeroTodo {
  @override
  Future<void> start() async {
    await super.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

/// 窗口驱动器：copyWith 写点与生产 `_beginStage` 同帧律（_beginStage =
/// _stageExit + copyWith + _checkpoint + _stageEnter，全同步——源码锁③
/// 钉死），仅复现帧时序，不替代生产源码锁。
class _ProbePipeline extends PipelineController {
  @override
  PipelineState build() => const PipelineState();

  void writeStage(String stage) => state = state.copyWith(
        phase: PipelinePhase.running,
        stage: stage,
        pending: 1,
        startedAt: DateTime.now().millisecondsSinceEpoch,
      );
}

/// 扫描空闲（无 cancel 标记 / 无 MediaStore 平台调用）。
class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

/// D1 seam 观测：管线经 provider seam 调补嵌（不落穿块级路径）。
class _OcrVecNoop extends OcrVecController {
  int backfillCalls = 0;
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {
    if (backfillOnly) backfillCalls++;
  }
}

/// album_page.dart:268 的横幅托管条件镜像（running 才渲染 stage 文案）。
class _BannerHost extends ConsumerWidget {
  const _BannerHost();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pipeline = ref.watch(pipelineControllerProvider);
    return pipeline.phase == PipelinePhase.running
        ? PipelineBanner(stage: pipeline.stage, pending: pipeline.pending)
        : const SizedBox.shrink();
  }
}

AppDatabase _seededDb(Directory tmp, {required bool withVisualVec}) {
  final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  final thumb = File('${tmp.path}/thumb.jpg')
    ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
  // 与 stage_isolation/T1 同款最小种子：kind='video'+真 thumb 绕平台通道；
  // dir_route 命中绕 SO；face_meta 预置。
  db.photoMeta.upsert(PhotoMeta(
    id: 'p1',
    path: 'p1',
    sha256: 's1',
    modality: MediaModality.photo,
    kind: 'video',
    thumbPath: thumb.path,
  ));
  db.db.execute(
      "INSERT INTO dir_route(dir_name,route,conf,src) VALUES ('Camera','visual',0.9,'test')");
  db.db.execute(
      'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', ['p1', 0]);
  if (withVisualVec) {
    // 健康云档前提：enrich 已回传视觉向量 → 真控制器 todo=0（零 HTTP）。
    db.visualVec.upsert('p1', Float32List(1152));
  }
  return db;
}

/// 帧级采样记录（②锚）。
class _FrameLog {
  int vectorizeFrames = 0;
  int enrichFrames = 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  test('①真车道事件轮探针：vectorize 与 dedup2 写点之间零事件轮（帧不可渲染）',
      () async {
    final tmp = Directory.systemTemp.createTempSync('t2_probe');
    final db = _seededDb(tmp, withVisualVec: true);
    final recorder = _OcrVecNoop();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      ocrVecControllerProvider.overrideWith(() => recorder),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final notifier = c.read(pipelineControllerProvider.notifier);
    final sw = Stopwatch()..start();
    int? writeUsVectorize;
    int? writeUsDedup2;
    var probeFired = false;
    Timer? probe;
    notifier.listenSelf((prev, next) {
      if (next.stage == 'vectorize' && writeUsVectorize == null) {
        writeUsVectorize = sw.elapsedMicroseconds;
        // 零延时探针：只有「事件轮」出现才会触发（vSync 帧回调同属事件
        // 轮任务）。写点间若零触发 = 零事件轮 = 帧不可能插在中间渲染。
        probe = Timer(Duration.zero, () => probeFired = true);
      }
      if (next.stage == 'dedup2' && writeUsDedup2 == null) {
        writeUsDedup2 = sw.elapsedMicroseconds;
        probe?.cancel();
      }
    });

    final ran = await notifier.runIfNeeded();

    expect(ran, isTrue, reason: '健康种子（T1 同款+visualVec 行）整轮应成功');
    expect(writeUsVectorize, isNotNull, reason: 'vectorize 写点必须真实发生');
    expect(writeUsDedup2, isNotNull, reason: 'dedup2 写点必须真实发生');
    expect(probeFired, isFalse,
        reason: 'D6：两次 stage 写点之间零事件轮——vSync 帧回调（同属事件轮'
            '任务）不可能插在中间渲染「生成视觉向量」。若变红=窗口出现了'
            '真挂起（回归），按计划 T2(b) N≥1 分支走 fail-open 守卫');
    // 间距不作断言：同一事件轮内的同步 DB/构造工作可占真实毫秒（实测
    // ~13ms），但它阻塞帧而非产生帧——帧只能落在事件轮上，探针已钉死。
    final gapUs = writeUsDedup2! - writeUsVectorize!;
    expect(recorder.backfillCalls, 1, reason: 'D5 补嵌 seam 每轮恰一笔');
    debugPrint('[t2-evidence] probe lane: gapUs=$gapUs probeFired=$probeFired');
  });

  testWidgets('②帧级采样锚：健康窗口零可见帧、enrich 跨帧段必被见到',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('t2_dwell_anchor');
    final db = _seededDb(tmp, withVisualVec: false);
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final c = ProviderContainer(overrides: [
      // 冷启 DB 解析窗：10ms 后就绪（早于 enrich 段结束），窗口期已热。
      appDatabaseProvider.overrideWith((ref) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return db;
      }),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      vectorizeControllerProvider.overrideWith(_VectorizeZeroTodo.new),
      pipelineControllerProvider.overrideWith(_ProbePipeline.new),
      pipelineStageProgressProvider.overrideWith((ref) => const (0, 0)),
    ]);
    addTearDown(c.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(
        home: Scaffold(body: Column(children: [_BannerHost(), IngestStatusBar()])),
      ),
    ));

    // 经 provider 读取（attached notifier，ref 可用）。
    final vec = c.read(vectorizeControllerProvider.notifier) as _VectorizeZeroTodo;

    final notifier =
        c.read(pipelineControllerProvider.notifier) as _ProbePipeline;
    final log = _FrameLog();
    // 生产窗口驱动：enrich 段 40ms 真跨帧（网络往返形态，采样通道活性
    // 自证）→ 生产同款 await 链窗口（已热 DB future=纯 microtask）→
    // dedup2 段 40ms 跨帧。
    final driver = () async {
      // 生产 _tryOpenDb 先热 DB future（健康跑里 stage 期恒已解析）——
      // 不预热则窗口内首次读取要等 10ms，等于人为制造跨帧假阳性。
      await c.read(appDatabaseProvider.future);
      notifier.writeStage('enrich');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      notifier.writeStage('vectorize'); // 生产窗口写点 1（_beginStage 同帧律）
      await vec.start();
      notifier.writeStage('dedup2'); // 写点 2
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }();
    var pumps = 0;
    while (pumps < 120) {
      pumps++;
      await tester.pump(const Duration(milliseconds: 8));
      // R11 附：find.textContaining（banner「生成视觉向量中…」与状态条
      // 「智能整理中 · 第 4/12 步 · 生成视觉向量 …」皆子串嵌入）。
      if (find.textContaining('生成视觉向量').evaluate().isNotEmpty) {
        log.vectorizeFrames++;
      }
      if (find.textContaining('智能识别').evaluate().isNotEmpty) {
        log.enrichFrames++;
      }
    }
    await driver;
    await tester.pump(const Duration(milliseconds: 20));

    debugPrint('[t2-evidence] sampler anchor: pumps=$pumps '
        'enrichFrames=${log.enrichFrames} vectorizeFrames=${log.vectorizeFrames} '
        'vecStartCalls=${vec.startCalls}');
    expect(vec.startCalls, 1, reason: '窗口恰进入一次（锚非空转）');
    expect(log.enrichFrames, greaterThanOrEqualTo(1),
        reason: '采样通道活性自证：enrich 40ms 跨帧段必须被见到（排除失明假 N==0）');
    expect(log.vectorizeFrames, 0,
        reason: 'D6：生产同款 microtask-only 窗口零可见帧——两次写点不跨 '
            'pump。若变红=窗口 await 链出现真挂起（回归），按计划 T2(b) '
            'N≥1 分支走 fail-open 守卫，勿删锚凑绿');
  });

  testWidgets('②反事实对照：窗口真挂起时采样器必须见到可见帧（锚有牙）',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('t2_dwell_control');
    final db = _seededDb(tmp, withVisualVec: false);
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return db;
      }),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDwell.new),
      pipelineControllerProvider.overrideWith(_ProbePipeline.new),
      pipelineStageProgressProvider.overrideWith((ref) => const (0, 0)),
    ]);
    addTearDown(c.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(
        home: Scaffold(body: Column(children: [_BannerHost(), IngestStatusBar()])),
      ),
    ));

    // 经 provider 读取（attached notifier，ref 可用）。
    final vec = c.read(vectorizeControllerProvider.notifier) as _VectorizeZeroTodo;
    final notifier =
        c.read(pipelineControllerProvider.notifier) as _ProbePipeline;
    final log = _FrameLog();
    final driver = () async {
      // 生产 _tryOpenDb 先热 DB future（健康跑里 stage 期恒已解析）——
      // 不预热则窗口内首次读取要等 10ms，等于人为制造跨帧假阳性。
      await c.read(appDatabaseProvider.future);
      notifier.writeStage('enrich');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      notifier.writeStage('vectorize'); // 生产窗口写点 1（_beginStage 同帧律）
      await vec.start();
      notifier.writeStage('dedup2'); // 写点 2
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }();
    var pumps = 0;
    while (pumps < 120) {
      pumps++;
      await tester.pump(const Duration(milliseconds: 8));
      if (find.textContaining('生成视觉向量').evaluate().isNotEmpty) {
        log.vectorizeFrames++;
      }
      if (find.textContaining('智能识别').evaluate().isNotEmpty) {
        log.enrichFrames++;
      }
    }
    await driver;
    await tester.pump(const Duration(milliseconds: 20));

    debugPrint('[t2-evidence] control: vectorizeFrames=${log.vectorizeFrames} '
        'enrichFrames=${log.enrichFrames}');
    expect(log.vectorizeFrames, greaterThanOrEqualTo(1),
        reason: '反事实对照：窗口存在 30ms 真挂起时帧级采样必须检出'
            '「生成视觉向量」——否则锚的 N==0 无意义');
  });

  test('③源码锁：窗口恰一个 await、_beginStage 全同步、真控制器零挂起面',
      () {
    final pipelineSrc =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    final vecSrc =
        File('lib/features/vector/vectorize_controller.dart').readAsStringSync();
    final tongyiSrc =
        File('lib/data/embedding/tongyi_embedding.dart').readAsStringSync();

    // (a) 窗口形态：vectorize 写点 → dedup2 写点之间恰一个 await（=被测
    //     vectorize 控制器 start()），无第二个挂起点。
    final from = pipelineSrc.indexOf("_beginStage('vectorize')");
    final to = pipelineSrc.indexOf("_beginStage('dedup2')");
    expect(from, greaterThanOrEqualTo(0), reason: 'vectorize 写点存在');
    expect(to, greaterThan(from), reason: 'dedup2 写点在 vectorize 之后');
    final window = pipelineSrc.substring(from, to);
    expect('await'.allMatches(window).length, 1,
        reason: '窗口内恰一个 await（=vectorize start）——多出的挂起会跨事件'
            '轮让阶段闪现（T2 回归面）');
    expect(window, contains('vectorizeControllerProvider.notifier).start()'));

    // (b) _beginStage 全同步（写点帧律 = copyWith 帧律）。
    final b0 = pipelineSrc.indexOf('void _beginStage');
    final b1 = pipelineSrc.indexOf('void _printStageSummary');
    expect(b0, greaterThanOrEqualTo(0));
    expect(b1, greaterThan(b0));
    expect(pipelineSrc.substring(b0, b1), isNot(contains('await')),
        reason: '_beginStage 必须全同步——其内的挂起会让每次阶段切换都可跨帧');

    // (c) 真控制器 todo=0 路径零事件轮挂起：start() 到终态写点之间恰两
    //     个 await（已热 DB future + embedAll），无 Future.delayed/Timer。
    final s0 = vecSrc.indexOf('Future<void> start()');
    final s1 = vecSrc.indexOf('VectorizePhase.done');
    expect(s0, greaterThanOrEqualTo(0));
    expect(s1, greaterThan(s0));
    final startBody = vecSrc.substring(s0, s1);
    expect('await'.allMatches(startBody).length, 2,
        reason: 'start() 的 await 面=appDatabaseProvider.future + embedAll '
            '两处——新增挂起（如 Future.delayed）会让 todo=0 路径跨事件轮');
    expect(startBody, isNot(contains('Future.delayed')));
    expect(startBody, isNot(contains('Timer(')));
    expect(startBody, contains('appDatabaseProvider.future'));
    expect(startBody, contains('.embedAll('));

    // (d) embedAll 零 todo 早返先于一切 await（todo=0 ⇒ 零 HTTP 零挂起）。
    final e0 = tongyiSrc.indexOf('Future<List<String>> embedAll(');
    final e1 = tongyiSrc.indexOf('if (total == 0) return const [];');
    expect(e0, greaterThanOrEqualTo(0));
    expect(e1, greaterThan(e0), reason: '零 todo 早返存在');
    final firstAwaitInEmbedAll = tongyiSrc.indexOf('await', e0);
    expect(e1, lessThan(firstAwaitInEmbedAll),
        reason: '早返必须在 embedAll 首个 await 之前——todo=0 时零 HTTP 零'
            '事件轮挂起（FACTS-6 契约）');
  });
}
