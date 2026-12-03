// 尾段阶段隔离：云端六阶段链单段失败不阻断后续阶段，但整轮必须标 error
// 并保留断点（否则相册页显示「照片整理完成」而视觉向量其实没生成）。
// 控制组：六阶段全成功 → done。
// override idiom = t5_reenrich_done_test.dart（真启一条照片的云档管线，
// 平台/网络班用 NoOp Notifier 顶替）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

/// 同 EnrichNotifierTest：start() 不打真公网、不返失败张。
class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      <String>[];
}

/// vectorize 阶段抛错：模拟单段瞬态失败（旧代码会炸掉整轮）。
class _VectorizeThrow extends VectorizeController {
  @override
  Future<void> start() async {
    throw StateError('vectorize 阶段瞬态失败（测试注入）');
  }
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

/// ocrvec 阶段记录器：vectorize 炸了它也必须被调到（隔离断言的核心）。
class _OcrVecRecorder extends OcrVecController {
  bool called = false;
  bool calledAsBackfill = false;
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {
    called = true;
    if (backfillOnly) calledAsBackfill = true;
  }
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

/// 事件重建记录器：F4 回归的观测点（尾段是否被连坐跳过）。
class _EventRecorder extends EventController {
  bool called = false;
  @override
  Future<void> rebuild() async {
    called = true;
  }
}

/// OCR 泳道注入抛错：DAG 泳道失败台账（#234）的故障注入点。
class _OcrLaneBoom extends OcrController {
  @override
  Future<void> start({int? limit}) async {
    throw StateError('OCR 泳道瞬态失败（测试注入）');
  }
}

/// OCR 正常（默认云端路径不触发兜底）。
class _OcrDone extends OcrController {
  @override
  Future<void> start({int? limit}) async {}
}

/// OCR 兜底一次失败后放行（tail 段在此后照常跑）。
class _OcrFailOnce extends OcrController {
  int calls = 0;
  @override
  Future<void> start({int? limit}) async {
    if (calls++ == 0) throw StateError('OCR 兜底瞬态失败（测试注入）');
  }
}

/// enrich 返回失败张，驱动云端路径的 OCR 兜底段。
class _EnrichWithFailures extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const ['p1'];
}

/// 事件重建注入抛错：#233 双记场景的尾段故障注入点（尾段无逐段 try，
/// 抛错直达 run 级 catch 的 _recordFailure）。
class _EventBoom extends EventController {
  @override
  Future<void> rebuild() async {
    throw StateError('events 尾段瞬态失败（测试注入）');
  }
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

  ProviderContainer makeContainer({
    required _OcrVecRecorder recorder,
    required VectorizeController vectorize,
    EventController Function()? events,
    OcrController Function()? ocrController,
    EnrichController Function()? enrichController,
    OcrVecController Function()? ocrVec,
  }) {
    final tmp = Directory.systemTemp.createTempSync('stage_isolation_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    // kind='video' + 真 thumb：_healBrokenThumbs 不走平台通道。
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: 'p1',
      sha256: 's1',
      modality: MediaModality.photo,
      kind: 'video',
      thumbPath: thumb.path,
    ));
    // 目录路由缓存命中 → CarrierService 不打 SO。
    db.db.execute(
        "INSERT INTO dir_route(dir_name,route,conf,src) VALUES ('Camera','visual',0.9,'test')");
    db.db.execute(
        'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', ['p1', 0]);

    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(() => vectorize),
      ocrVecControllerProvider.overrideWith(ocrVec ?? (() => recorder)),
      eventControllerProvider.overrideWith(events ?? _EventDone.new),
      ocrControllerProvider.overrideWith(ocrController ?? _OcrDone.new),
      enrichControllerProvider.overrideWith(enrichController ?? _EnrichDone.new),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });
    return c;
  }

  test('vectorize 抛错不阻断 ocrvec，整轮落 error 而非 done', () async {
    final recorder = _OcrVecRecorder();
    final c = makeContainer(
        recorder: recorder, vectorize: _VectorizeThrow());
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isFalse, reason: '部分阶段失败不得回报「本轮执行成功」');
    expect(recorder.called, isTrue,
        reason: 'vectorize 抛错后 ocrvec 仍必须执行（逐段隔离）');
    expect(notifier.state.phase, PipelinePhase.error,
        reason: '缺口必须可见，勿显示「照片整理完成」');
    expect(notifier.state.stage, 'vectorize',
        reason: '失败条指向第一个失败阶段');
    expect(notifier.state.error, contains('vectorize'));
    final cp = jsonDecode(prefs.getString('pipeline_stage_checkpoint')!)
        as Map<String, dynamic>;
    expect(cp['stage'], 'vectorize',
        reason: '尾段各阶段的 _checkpoint 会把 stage 推成 evtidx，'
            '收尾必须补写回首个失败段（F4）');
    expect(cp['failCount'], 1, reason: '连败计数必须落盘供下次自动门使用');
  });

  test('F4：前置段失败后独立尾段照跑（events 不被连坐）', () async {
    // 故障窗形态：vectorize 类瞬态失败。尾段 modality/naming/events/
    // evtidx 不依赖向量，连坐跳过会让事件视图静默冻结（F4 回归）。
    final recorder = _OcrVecRecorder();
    final events = _EventRecorder();
    final c = makeContainer(
        recorder: recorder, vectorize: _VectorizeThrow(), events: () => events);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isFalse, reason: '有缺口就不许报成功');
    expect(events.called, isTrue,
        reason: '事件重建与 vectorize 无关，必须照跑（F4：return false 提早退出'
            '会让事件视图在故障窗内静默冻结）');
    expect(notifier.state.phase, PipelinePhase.error,
        reason: '尾段跑完仍须落 error，勿显示「照片整理完成」');
  });

  test('六阶段全成功 → 整轮 done 且清断点（控制组）', () async {
    final recorder = _OcrVecRecorder();
    final c = makeContainer(recorder: recorder, vectorize: _VectorizeDone());
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isTrue);
    expect(recorder.called, isTrue);
    expect(notifier.state.phase, PipelinePhase.done);
    expect(prefs.getString('pipeline_stage_checkpoint'), isNull,
        reason: '全绿一轮不得留下中断假信号');
  });

  test('#234：云端 OCR 兜底失败时独立尾段照跑，失败段入台账不误报 done', () async {
    // 云端路径：enrich 返回失败张 → 触发 ocr 兜底（首调失败、重试放行）；
    // 尾段的 vectorize 瞬态失败入台账并留断点，OCR/events 不连坐跳过。
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
    final recorder = _OcrVecRecorder();
    final events = _EventRecorder();
    final c = makeContainer(
      recorder: recorder,
      vectorize: _VectorizeThrow(),
      events: () => events,
      ocrController: () => _OcrFailOnce(),
      enrichController: () => _EnrichWithFailures(),
    );
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isFalse, reason: 'OCR 兜底失败不得回报「本轮执行成功」');
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.stage, 'vectorize', reason: '失败条指向入账的尾段');
    expect(recorder.called, isTrue, reason: 'OCR 失败后 vectorize/补嵌照常跑完');
    expect(events.called, isTrue, reason: '独立尾段不能被 OCR 失败连坐跳过');
    final cp = jsonDecode(prefs.getString('pipeline_stage_checkpoint')!)
        as Map<String, dynamic>;
    expect(cp['stage'], 'vectorize',
        reason: '整轮收尾把断点补回入账的失败段（OCR 首调瞬态失败不在尾段台账）');
    expect(cp['failCount'], 1, reason: '连败按轮计，OCR 失败当刻入账一次');
  });

  test('陈旧 enrich_mode=legacy 不影响云端路径与整轮成功', () async {
    // 老包把开关拨到 legacy，更新后偏好值仍留在盘上；管线不再读它，
    // 云端路径照跑、整轮 done、无失败断点。
    SharedPreferences.setMockInitialValues({
      'enrich_mode': 'legacy',
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
    final recorder = _OcrVecRecorder();
    final c = makeContainer(recorder: recorder, vectorize: _VectorizeDone());
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isTrue, reason: '陈旧档位值不得拖住云端路径');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(recorder.called, isTrue, reason: '云端向量补嵌照常跑');
    expect(prefs.getString('pipeline_stage_checkpoint'), isNull,
        reason: '陈旧偏好值不制造假断点');
  });

  test('#233：云端 OCR 兜底失败 + 尾段抛错同轮只计一格连败（failCount==1）', () async {
    // OCR 兜底失败当刻 _recordFailure 入账；随后 events 尾段抛到 run 级 catch
    // 再记一次——run 内去重后不得再 +1，否则一轮烧光两格连败额度。
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
    final recorder = _OcrVecRecorder();
    final c = makeContainer(
      recorder: recorder,
      vectorize: _VectorizeDone(),
      events: () => _EventBoom(),
      ocrController: () => _OcrLaneBoom(),
      enrichController: () => _EnrichWithFailures(),
    );
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isFalse);
    expect(notifier.state.phase, PipelinePhase.error);
    final cp = jsonDecode(prefs.getString('pipeline_stage_checkpoint')!)
        as Map<String, dynamic>;
    expect(cp['stage'], 'ocr',
        reason: 'OCR 兜底抛错走 run 级 catch，断点停在真实失败段');
    expect(cp['failCount'], 1,
        reason: '同一轮内两次失败记录须去重，只计一格连败');
  });

}
