// FixB：启动门闸序列化 + reenrich 清表前断点。
// ① startupGate 未完成前 runIfNeeded 不碰任何 DB/文件；门闸失败也不永久挡住。
// ② reenrich 失败后断点 stage=reenrich，成功一轮后断点被清除。
// ③ 标签表覆盖 reenrich slug（中文纯字）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

import '../../helpers/db_kit.dart';

const checkpointKey = 'pipeline_stage_checkpoint';

class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
}

/// 立即抛错：让 reenrich 后的 runIfNeeded 落 error，模拟清表后进程被杀。
/// 用 EventController.rebuild 抛错更稳：enrich 的整批异常会被本地 OCR
/// 兜底吞掉（既有设计），events 是外层 catch 的直接命中点。
class _EventThrow extends EventController {
  @override
  Future<void> rebuild() async => throw StateError('events boom (fixB test)');
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

class _OcrVecDone extends OcrVecController {
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {}
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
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

  Future<void> flush() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// 云档一条照片，真 thumb（_healBrokenThumbs 不走平台通道）+ 路由缓存
  /// （CarrierService 不打 SO）；下游全 NoOp，管线可跑到底。
  ProviderContainer fullPipeline(AppDatabase db, {EventController? events}) =>
      ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        ingestControllerProvider.overrideWith(_IngestIdle.new),
        enrichControllerProvider.overrideWith(_EnrichDone.new),
        vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
        ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
        eventControllerProvider
            .overrideWith(() => events ?? _EventDone()),
      ]);

  AppDatabase seededDb(Directory tmp) {
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumb.path));
    db.db.execute(
        "INSERT INTO dir_route(dir_name,route,conf,src) VALUES ('Camera','visual',0.9,'test')");
    db.db.execute(
        'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', ['p1', 0]);
    return db;
  }

  (AppDatabase, Directory) fixture(String prefix) {
    final tmp = Directory.systemTemp.createTempSync(prefix);
    final db = seededDb(tmp);
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    return (db, tmp);
  }

  test('① startupGate 未完成：runIfNeeded 在门后等待，不提前读库/写文件',
      () async {
    final (db, _) = fixture('fixb_gate_');
    final gate = Completer<void>();
    var dbRead = 0;
    // 真 enrich 走网络/平台通道会挂测试 zone；此处只需证明门闸放行后
    // 管线确实进入 DB 读取，假件让下游全空转。
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async {
        dbRead++;
        return db;
      }),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
      c.dispose();
    });
    PipelineController.startupGate = gate.future;

    final run = c.read(pipelineControllerProvider.notifier).runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(dbRead, 0, reason: '门闸未完成前管线不得碰 DB');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(checkpointKey), isNull,
        reason: '门闸未完成前不得写任何断点/文件');
    gate.complete();
    expect(await run, isTrue, reason: '门闸完成后管线正常进入全链');
    expect(dbRead, greaterThan(0), reason: '门闸完成后管线正常继续');
  });

  test('①b startupGate 失败：管线不永久卡死', () async {
    final (db, _) = fixture('fixb_gate_fail_');
    final c = fullPipeline(db);
    addTearDown(c.dispose);
    PipelineController.startupGate = Completer<void>().future;
    // 抛错型 Future：先消费避免测试 zone 收到未处理异步错误。
    PipelineController.startupGate = Future<void>.error(
        StateError('migration boom (fixB test)'));
    await PipelineController.startupGate!.catchError((_) {});

    final notifier = c.read(pipelineControllerProvider.notifier);
    final ran = await notifier.runIfNeeded();
    expect(ran, isTrue, reason: '迁移失败不得把管线挡在门外');
  });

  test('② reenrich 清表前落断点：失败后 stage=reenrich，成功一轮清掉',
      () async {
    final (db, _) = fixture('fixb_reenrich_');
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    final prefs = await SharedPreferences.getInstance();

    // 失败腿：events 抛 → 整轮 error，清表痕迹必须仍在。
    final failC = fullPipeline(db, events: _EventThrow());
    addTearDown(failC.dispose);
    final failResult =
        await failC.read(pipelineControllerProvider.notifier).reenrich();
    await flush();
    expect(failResult, startsWith('failed'));
    final raw = prefs.getString(checkpointKey);
    expect(raw, isNotNull,
        reason: '清表后跑挂必须留下持久痕迹，不能静默丢掉整张 OCR 表');
    final cp = jsonDecode(raw!) as Map<String, dynamic>;
    expect(cp['stage'], 'reenrich',
        reason: '断点标回 reenrich，下次启动知道 OCR 表已被清空');
    expect(cp['failCount'], greaterThanOrEqualTo(1));
    expect(pipelineStageLabel(cp['stage'] as String), '全库重跑识别');

    // 成功腿：全 NoOp 假件，runIfNeeded 走 done → 清断点。
    final okC = fullPipeline(db);
    addTearDown(okC.dispose);
    final okResult =
        await okC.read(pipelineControllerProvider.notifier).reenrich();
    await flush();
    expect(okResult, 'reenrich done');
    expect(prefs.getString(checkpointKey), isNull,
        reason: '成功一轮后断点必须清除');
  });
}
