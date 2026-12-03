/// A6：_inFlight 真实并发锁——上轮残显可清，真在跑必须挡住三个入口。
/// 用 Completer 门控 enrich 阶段构造真实并发（_inFlight 私有，不可直接置位）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

import '../../helpers/db_kit.dart';

/// 阻塞在 start() 内直至 gate 完成；首跑必须真进入管线才能挡住并发。
class _GatedEnrich extends EnrichController {
  final Completer<void> entered;
  final Completer<void> release;

  _GatedEnrich(this.entered, this.release);

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    entered.complete();
    await release.future;
    return <String>[];
  }
}

/// 门释放后下游各阶段一律 NoOp：并发断言不依赖公网/平台插件。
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

  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    db = tempDb();
  });

  test('真在跑保护：并发 runIfNeeded/reenrich/reface 全被 _inFlight 挡住，完成后释放',
      () async {
    final tmp = Directory.systemTemp.createTempSync('in_flight_thumb_');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumb.path));

    final entered = Completer<void>();
    final release = Completer<void>();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider
          .overrideWith(() => _GatedEnrich(entered, release)),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      c.dispose();
      tmp.deleteSync(recursive: true);
    });

    final notifier = c.read(pipelineControllerProvider.notifier);
    final first = notifier.runIfNeeded();
    await entered.future;
    expect(notifier.state.phase, PipelinePhase.running,
        reason: '首跑真在管线内，_inFlight=true');

    expect(await notifier.runIfNeeded(), isFalse,
        reason: '并发 runIfNeeded 必须被 _inFlight 门挡住');
    expect(await notifier.reenrich(), 'busy',
        reason: 'reenrich 的 busy 门读 _inFlight，不读 state.phase');
    expect(await notifier.reface(), 'busy',
        reason: 'reface 的 busy 门读 _inFlight，不读 state.phase');
    expect(db.db.select('SELECT COUNT(*) AS c FROM ocr_meta').first['c'], 0,
        reason: '被挡住的 reenrich/reface 不得清表或动 DB');

    release.complete();
    await first;
    expect(notifier.state.phase, isNot(PipelinePhase.running),
        reason: '首跑结束不得残留 running');

    // 门已释放：先把 todo 排空（管线不写 visual_vec/ocr_meta），再置一个
    // 残显 running，第三次调用必须进入 noop 分支清为 idle，而不是被
    // _inFlight 挡在门外留下 running。
    //
    // B-3/B-4 起，首跑尾段失败不再谎报 done，而是保留断点（phase=error）
    // 供下轮补跑。本用例的首跑正是这种情况（下游各阶段被 override 成
    // NoOp，dedup2/tags/carrier/cluster 仍会真实抛错），断点会存活下来，
    // 于是第三次调用会走「补跑后段」而非 noop——那是新契约的正确行为。
    // 本用例验的是「残留 running 可被清扫」，故先按「上轮干净收尾」把断点
    // 清掉，隔离掉补跑分支；断点保留语义另有 fixb_gate_and_reenrich_test 覆盖。
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('pipeline_stage_checkpoint');
    db.db.execute('DELETE FROM photo_meta');
    notifier.state = const PipelineState(
        phase: PipelinePhase.running, stage: 'recluster');
    expect(await notifier.runIfNeeded(), isFalse);
    expect(notifier.state.phase, PipelinePhase.idle,
        reason: 'finally 释放 _inFlight 后，残显清扫分支可达');
    expect(notifier.state.stage, '');
  });
}
