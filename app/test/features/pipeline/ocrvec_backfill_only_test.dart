// Plan C T1 DB 级/分支语义锁（R9/R10）：
// ① runIfNeeded 云档路径经 provider seam 以 backfillOnly:true 调 ocrvec 控制器
//    （R9 核心可观测点），text_block_vec3 历史行原样保留、零新增（stop-not-delete）；
// ② start(backfillOnly:true) 直测：跳过全部块级规划/嵌入（countBlocks 恒 0）、
//    终态 done；DB 异常不重抛（R10 外层吞错契约——backfillOcrFullVecs 只吞
//    per-batch 嵌入异常，DB/provider 异常必须由分支自身吞掉，失败也落 done）。
// override idiom = stage_isolation_test.dart（云档管线离线跑通的最小种子）。
library;

import 'dart:io';
import 'dart:typed_data';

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
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      <String>[];
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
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

/// R9 核心可观测点：记录是否收到 backfillOnly: true 的真 fake
/// （空转 fake 会让「走的是补嵌而非整条 start()」断言失效，禁用）。
class _BackfillRecorder extends OcrVecController {
  int backfillCalls = 0;
  int blockCalls = 0;
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {
    if (backfillOnly) {
      backfillCalls++;
    } else {
      blockCalls++;
    }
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

  test('runIfNeeded 云档路径：seam 发 backfillOnly，块表历史行零新增', () async {
    final tmp = Directory.systemTemp.createTempSync('ocrvec_stop_a');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    // 与 stage_isolation 同款最小种子：kind='video'+真 thumb 绕平台通道；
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
    // 历史块行 ×2：stop-not-delete——原样保留、本轮零新增。
    db.textBlockVec3.upsertBlock('hist1#b0', 'hist1', Float32List(1024));
    db.textBlockVec3.upsertBlock('hist2#name', 'hist2', Float32List(1024));

    final recorder = _BackfillRecorder();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(() => recorder),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final notifier = c.read(pipelineControllerProvider.notifier);
    final ran = await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ran, isTrue, reason: '健康种子整轮应成功（无阶段失败）');
    expect(recorder.backfillCalls, 1,
        reason: 'R9：云档 lane 恰一笔 backfillOnly:true seam 调用');
    expect(recorder.blockCalls, 0, reason: '块级路径不得被管线触发');
    expect(db.textBlockVec3.countBlocks(), 2,
        reason: '历史行保留、本轮零新增（stop-not-delete DB 级证据）');
  });

  test('start(backfillOnly:true)：块级全跳（零块写入）、终态 done', () async {
    final tmp = Directory.systemTemp.createTempSync('ocrvec_stop_b');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    // td 图 + 有 OCR 文本 + 已有全文向量行 → 补嵌 todo=0（离线零网络）；
    // 若分支被破坏落穿块级路径，会按 td 语料规划块并打真网络 → 超时响红。
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: 'DCIM/p1.jpg',
      sha256: 's1',
      modality: MediaModality.photo,
      textDominant: true,
    ));
    db.db.execute(
        "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
        "VALUES ('p1', 'hello world', 0.1, 5, 'done', 'mlkit', 0)");
    db.ocrFullVec.upsert('p1', Float32List(1024));

    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final oc = c.read(ocrVecControllerProvider.notifier);
    oc.setApiKey('offline-test-key');
    await oc.start(backfillOnly: true);

    expect(oc.state.phase, OcrVecPhase.done);
    expect(db.textBlockVec3.countBlocks(), 0,
        reason: '补嵌分支对 text_block_vec3 零写入（stop-not-delete 分支契约）');
    expect(db.ocrFullVec.count(), 1, reason: '全文向量行幂等不受影响');
  });

  test('R10 吞错契约：DB 异常不重抛、终态恒 done', () async {
    final tmp = Directory.systemTemp.createTempSync('ocrvec_stop_c');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(() {
      c.dispose();
      tmp.deleteSync(recursive: true);
    });

    final oc = c.read(ocrVecControllerProvider.notifier);
    oc.setApiKey('offline-test-key');
    db.close(); // DB 异常注入：closed 库上一切查询即抛（embedBatch 不可注入）
    // 不得重抛——等价旧 oc.start() 全身 try/catch 吞一切语义（R10）。
    await oc.start(backfillOnly: true);

    expect(oc.state.phase, OcrVecPhase.done,
        reason: 'R10：失败也落 done，绝不把 error 态带进管线');
  });
}
