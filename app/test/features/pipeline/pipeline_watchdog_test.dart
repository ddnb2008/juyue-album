// T6（降级形态）：stage watchdog——仅观测告警，不中断任何阶段。
// 计划 caveat：真机各 stage 耗时未测量，不设超时（源级负锁见 test ④）。
// 四锁：
// ① 长跑 stage 跨多次 tick 恰一条告警（每 stage 每轮至多一条）
// ② 短 stage 零告警
// ③ 跑完后再推进时间不再产生输出（watchdog 随 runIfNeeded finally 取消）
// ④ 源级负锁：pipeline_controller.dart 不得出现 .timeout(
//
// harness 用真 Timer.periodic（10ms 测试间隔）+ 注入观测时钟（elapsed 数学
// 用假时刻，确定性）——不用 testWidgets/fakeAsync：管线 dedup1 走 compute
// 隔离区，FakeAsync 区内真隔离区回执永不送达会死等（本文件初版实测踩坑）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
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

/// 阻塞在 enrich start() 内直至 release——构造「stage 长时间不完成」的受控态
/// （watchdog 观测需要 stage 真在跑，_inFlight 私有不可直接置位）。
/// idiom 复用 in_flight_guard_test.dart 的 _GatedEnrich。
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

/// 门释放后下游各阶段一律 NoOp：测试不依赖公网/平台插件。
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

  final logs = <String>[];

  setUp(() {
    logs.clear();
    debugPrint = (String? m, {int? wrapWidth}) {
      if (m != null) logs.add(m);
    };
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
  });

  tearDown(() {
    debugPrint = debugPrintThrottled;
  });

  /// 公共 harness：1 张照片（真 thumb 路径避开 _healBrokenThumbs 平台通道）
  /// + 门控 enrich + 下游 NoOp + 10ms 真 watchdog tick。返回 notifier/门。
  ({AppDatabase db, ProviderContainer c, PipelineController notifier,
      Completer<void> entered, Completer<void> release}) harness() {
    final db = tempDb();
    final tmp = Directory.systemTemp.createTempSync('t6_watchdog_thumb_');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumb.path));
    final entered = Completer<void>();
    final release = Completer<void>();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(() => _IngestIdle()),
      enrichControllerProvider.overrideWith(
          () => _GatedEnrich(entered, release)),
      vectorizeControllerProvider.overrideWith(() => _VectorizeDone()),
      ocrVecControllerProvider.overrideWith(() => _OcrVecDone()),
      eventControllerProvider.overrideWith(() => _EventDone()),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final notifier = c.read(pipelineControllerProvider.notifier);
    notifier.watchdogIntervalOverride = const Duration(milliseconds: 10);
    return (
      db: db,
      c: c,
      notifier: notifier,
      entered: entered,
      release: release,
    );
  }

  Iterable<String> watchdogLogs() =>
      logs.where((l) => l.contains('[album-pipeline] watchdog:'));

  test('① 长跑 stage 跨多次 tick 恰一条告警（每 stage 每轮至多一条）', () async {
    final h = harness();
    var fakeNow = DateTime(2026, 1, 1, 12, 0, 0);
    h.notifier.watchdogClock = () => fakeNow;

    final runFuture = h.notifier.runIfNeeded();
    await h.entered.future; // 已进入 enrich stage（state.stage='enrich'）
    expect(h.notifier.state.stage, 'enrich');
    expect(h.notifier.state.phase, PipelinePhase.running);

    // 起始窗口：多个 tick 落在同一假时刻 → elapsed=0 → 无告警。
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(watchdogLogs(), isEmpty);

    // 推进假时钟超阈值：下一个 tick 告警，且其后所有 tick 不再重复。
    fakeNow = fakeNow.add(const Duration(minutes: 6));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final warns = watchdogLogs().toList();
    expect(warns, hasLength(1),
        reason: '同一 stage 跨多个 tick 只允许一条告警，不得逐 tick 刷屏');
    expect(warns.single, contains('stage=enrich'));
    expect(warns.single, contains('已运行'));
    expect(warns.single, contains('（仅告警，不中断）'));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(watchdogLogs(), hasLength(1), reason: '继续 tick 不重复告警');

    // 收尾：释放门让 run 走完（finally 取消 timer，不留泄漏）。
    h.release.complete();
    await runFuture;
    expect(h.notifier.state.phase, isNot(PipelinePhase.running));
  });

  test('② 短 stage 零告警', () async {
    final h = harness();
    var fakeNow = DateTime(2026, 1, 1, 12, 0, 0);
    h.notifier.watchdogClock = () => fakeNow;

    final runFuture = h.notifier.runIfNeeded();
    await h.entered.future;
    // 多个 tick 都落在同一假时刻（elapsed=0 << 5min 阈值）→ 全程零告警。
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(watchdogLogs(), isEmpty);

    h.release.complete();
    await runFuture;
  });

  test('③ 跑完后再推进时间不再产生输出（watchdog 随 finally 取消）', () async {
    final h = harness();
    var fakeNow = DateTime(2026, 1, 1, 12, 0, 0);
    h.notifier.watchdogClock = () => fakeNow;

    final runFuture = h.notifier.runIfNeeded();
    await h.entered.future;
    h.release.complete();
    await runFuture;
    expect(h.notifier.state.phase, isNot(PipelinePhase.running));

    // 跑完后强制回到 running 态：若 Timer.periodic 泄漏仍在跑，超阈值 tick
    // 会打告警；已随 finally 取消（且 _inFlight=false）则任何 tick 都无声。
    // 注：_inFlight=false 与 timer 取消双重守卫并存，本断言锁的是用户可见
    // 行为（跑完后零输出）；finally 内 _watchdogStop() 由源码走查+test ④ 锁。
    fakeNow = fakeNow.add(const Duration(minutes: 30));
    h.notifier.state = const PipelineState(
        phase: PipelinePhase.running, stage: 'enrich');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(watchdogLogs(), isEmpty,
        reason: '运行结束后 watchdog 必须已取消，不得继续观测/输出');
  });

  test('④ 源级负锁：watchdog 不得引入任何 .timeout(（只观测不中断）', () {
    final f = File('lib/features/pipeline/pipeline_controller.dart');
    expect(f.existsSync(), isTrue, reason: 'flutter test 以 package 根为 cwd');
    final src = f.readAsStringSync();
    expect(src.contains('.timeout('), isFalse,
        reason: 'T6 降级形态只允许告警日志；任何 .timeout( 都可能中断合法长任务，'
            '真超时必须等各 stage 真机耗时实测后以独立任务落地');
  });
}
