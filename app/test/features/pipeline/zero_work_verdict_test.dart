// 说谎镜 F1/F2（2026-11-10）：enrich 一张没处理（门控/绊线/模型缺失）时，
// 管线**不得**落 done——此前三条零工作出口共用成功形状，管线照常走完并
// 弹「照片整理完成」，而新照片零向量零 OCR，下次开 App 重跑再弹一次。
// 同时锁 F2：错误/暂停原因必须进 state.error（横幅据此可见）。
library;

import 'dart:io';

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

/// 门控挡下：gated 态 + 空结果（生产控制器在未充电/未连 WiFi 时的真实形状）。
class _EnrichGated extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    state = state.copyWith(phase: EnrichPhase.gated);
    return <String>[];
  }
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

class _OcrVecDone extends OcrVecController {
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {}
}

class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      // 本地档：走 local branch（门控就发生在这里）
      'active_mode': 'local',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  test('本地档被门控挡下 → 整轮 error（不是 done），原因可见', () async {
    final tmp = Directory.systemTemp.createTempSync('zero_work_');
    final db = AppDatabase.openAt(File('${tmp.path}/album_local_egg2.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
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

    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichGated.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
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

    expect(ran, isFalse, reason: '一张没处理不得回报「本轮执行成功」');
    expect(notifier.state.phase, PipelinePhase.error,
        reason: 'error 态是横幅唯一可见通道；done 会弹「照片整理完成」');
    expect(notifier.state.stage, 'enrich');
    expect(notifier.state.error, contains('充电'),
        reason: 'F2：暂停原因必须进 error 原文，否则界面读不到');
  });
}
