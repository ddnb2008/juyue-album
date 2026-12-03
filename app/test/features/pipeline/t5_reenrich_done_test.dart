// T5（P2-4）② reenrich 四态回报：成功态真例 + ⑤ 现有 error 断言加强。
//
// 只增映射：reenrich_test.dart 既有 6 例（①清表 ②todo 覆盖 ③busy
// ④空库 noop ⑤failed ⑥陈旧 error）零删零改，本文件只补第 7 例
// 「真 reenrich done」；⑤ 的 stage 非空断言以只增方式追加到既有测试。
// override idiom = pipeline_gate_test.dart 的 EnrichNotifierTest（按符号名
// 定位，行号随批次漂移）；真启一条照片的云档管线，全部平台/网络班用
// NoOp Notifier 顶替，返回 'reenrich done' 且终态 phase=done、stage=''。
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
    show IngestController, IngestState, appDatabaseProvider,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

/// 同 EnrichNotifierTest：start() 不打真公网、不返失败张。
class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      <String>[];
}

/// 扫描空闲（无 cancel 标记 / 无 MediaStore 平台调用）。
class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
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

  test('⑦ 真 reenrich done：库非空、云档管线跑到底 → reenrich done 且终态清空',
      () async {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      // 版本门已消耗（v=2/c=0）：非空 todo 的策略门不会再触发全量重聚。
      'recluster_state': '{"v":2,"c":0}',
    });
    final tmp = Directory.systemTemp.createTempSync('t5_reenrich_done_');
    // DB 文件名恒 album.db（云档契约）。
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    // kind='video' + 真 thumb：_healBrokenThumbs 不会走 AssetEntity.fromId
    // 平台通道；真文件存在即跳过 healing。
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: 'p1',
      sha256: 's1',
      modality: MediaModality.photo,
      kind: 'video',
      thumbPath: thumb.path,
    ));
    // 目录路由缓存命中 → CarrierService 不打 SO；face_meta 行使人脸判据不缺。
    db.db.execute(
        "INSERT INTO dir_route(dir_name,route,conf,src) VALUES ('Camera','visual',0.9,'test')");
    db.db.execute(
        'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', ['p1', 0]);

    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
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
    final report = await notifier.reenrich();

    expect(report, 'reenrich done',
        reason: '库非空且管线跑到底必须回报成功，不得误报 noop/failed/busy');
    expect(notifier.state.phase, PipelinePhase.done);
    expect(notifier.state.stage, '', reason: '终态 copyWith 清空 stage');
    expect(notifier.state.error, isNull);
    // reenrich 的语义副作用：清 ocr_meta 表（既有 ① 已锁，这里补成功态）。
    expect(db.db.select('SELECT COUNT(*) AS c FROM ocr_meta').first['c'], 0);
  });
}
