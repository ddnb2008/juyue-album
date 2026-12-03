/// scanbar-ux T2（2026-11-15）：中央摄入门。
///
/// 设备实证（scanbar-ux A1 轮）：pause 侧生命周期触发会在全量扫描/增量同步
/// 进行中把管线拉起——「切屏就跳粗筛」。修复=_runIfNeededCore 入口按摄入
/// 状态早退（phase==scanning || syncing），一处覆盖全部自动触发点；手动
/// force（设置页/错误横幅重试钮）豁免——用户显式指令优先。
///
/// 同型：interrupted_scan_gate_test（H3 门）——「若门不挡，enrich 必被调用」
/// 的判别设计原样沿用。
///
/// T5（2026-11-21）：手动 force 不再豁免摄入门——扫描中排队、扫完经
/// runAfterIngest 恰好跑一次；原豁免锁测试④改为排队链锁测试。
/// fix round 1：取消终态的排队补跑必须真执行（原被取消门吞掉）+ 非扫描态
/// 返回值三态可辨（queued/ran/notRun，原 bool 把三者全压成 false）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/data/media/media_scanner.dart' show ScanResult;
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart' show testPhotoMeta;

/// 记录 start() 调用的 enrich 替身（interrupted_scan_gate_test 同型）。
class _EnrichStartSpy extends EnrichController {
  final void Function() onCallStart;
  _EnrichStartSpy(this.onCallStart);

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    onCallStart();
    return [];
  }
}

/// 固定初始态的 ingest 替身（interrupted_scan_gate_test 同型）。
class _StubIngestController extends IngestController {
  final IngestState initialState;
  _StubIngestController(this.initialState);

  @override
  IngestState build() => initialState;
}

/// 可切换相位的 ingest 替身：模拟同一进程内 scanning → done 的终态切换。
class _MutableIngest extends IngestController {
  _MutableIngest(this._initial);
  final IngestState _initial;

  @override
  IngestState build() => _initial;

  /// 模拟扫描终态切换（Riverpod 的 state setter，非自造字段）。
  void publishDone() =>
      state = const IngestState(phase: IngestPhase.done, hasLibrary: true);

  /// 取消终态：phase=done + cancelled=true（scan 落 done 的非 error 终态）。
  void publishCancelled() => state = const IngestState(
      phase: IngestPhase.done,
      hasLibrary: true,
      lastResult: ScanResult(
          processed: 5, skipped: 0, removed: 0, cancelled: true));

  /// 扫描终态已落、resync 尾段已抢先置 syncing=true（fix round 2 MAJOR
  /// 的现场序列：ingest finally 先 unawaited(_syncIncremental()) 再消费旗标）。
  void publishDoneWithResync() => state = const IngestState(
      phase: IngestPhase.done, hasLibrary: true, syncing: true);

  /// resync 真正收尾：syncing 复位后再次触发，排队旗标若仍在则应在此消费。
  void publishSyncIdle() =>
      state = const IngestState(phase: IngestPhase.done, hasLibrary: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('scanbar-ux T2: 摄入进行中 → runIfNeeded 不自动起跑', () {
    late File dbFile;
    Directory? tmpDir;
    late AppDatabase db;
    late bool enrichStartWasCalled;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('scanbar_ingest_gate');
      dbFile = File('${tmpDir!.path}/album.db');
      db = AppDatabase.openAt(dbFile);
      enrichStartWasCalled = false;
    });

    tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

    ProviderContainer makeContainer({required IngestState ingestState}) {
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      return ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichStartWasCalled = true)),
        ingestControllerProvider
            .overrideWith(() => _StubIngestController(ingestState)),
      ]);
    }

    void seedPendingPhoto() {
      // todo 非空（无 vec/ocr 行）+ 真实 thumb 文件（heal 跳过）：
      // 保证「若门不挡，enrich 必被调用」。
      final thumbFile = File('${dbFile.parent.path}/thumb_p1.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumbFile.path));
    }

    test('① 全量扫描中（phase=scanning）→ 早退，enrich 不被调用', () async {
      final c = makeContainer(
          ingestState: const IngestState(phase: IngestPhase.scanning));
      addTearDown(c.dispose);
      seedPendingPhoto();

      final result =
          await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      expect(result, isFalse, reason: '扫描进行中 runIfNeeded 必须早退');
      expect(enrichStartWasCalled, isFalse,
          reason: '扫描进行中管线绝不能被自动拉起（「切屏就跳粗筛」的根治）');
    });

    test('② 增量同步中（syncing=true）→ 早退，enrich 不被调用', () async {
      final c = makeContainer(
          ingestState:
              const IngestState(phase: IngestPhase.idle, syncing: true));
      addTearDown(c.dispose);
      seedPendingPhoto();

      final result =
          await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      expect(result, isFalse, reason: '增量同步进行中 runIfNeeded 必须早退');
      expect(enrichStartWasCalled, isFalse,
          reason: '增量同步进行中管线绝不能被自动拉起');
    });

    test('③ 回归锁：摄入空闲 → 照常自动开跑（enrich 被调用）', () async {
      final c = makeContainer(
          ingestState: const IngestState(phase: IngestPhase.idle));
      addTearDown(c.dispose);
      seedPendingPhoto();

      try {
        await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      } catch (_) {
        // 测试环境无平台通道：enrich 之后的阶段可能抛——enrich 已被调用即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: '摄入空闲时 runIfNeeded 行为必须与修前完全一致（回归锁）');
    });

    test('④ 扫描中手动重试：排队不起跑，重复点仍只排一次', () async {
      final c = makeContainer(
          ingestState: const IngestState(phase: IngestPhase.scanning));
      addTearDown(c.dispose);
      seedPendingPhoto();
      final notifier = c.read(pipelineControllerProvider.notifier);

      expect(PipelineController.retryNeedsQueue(
          c.read(ingestControllerProvider)), isTrue);
      expect(await notifier.requestManualRetry(), ManualRetryOutcome.queued);
      expect(await notifier.requestManualRetry(), ManualRetryOutcome.queued);
      expect(enrichStartWasCalled, isFalse,
          reason: '扫描中排队的重试绝不能与扫描并发');
      expect(c.read(pipelineControllerProvider).retryQueued, isTrue,
          reason: '重复点保持单一排队旗标（幂等）');
    });

    test('⑤ 排队重试：摄入完成后自动跑一次，消费后旗标清零', () async {
      // 可切换相位的 stub：同一 controller 实例先见 scanning、后见 done，
      // 验证排队旗标跨相位存活且只消费一次（无定时器/轮询）。
      final ingest = _MutableIngest(const IngestState(phase: IngestPhase.scanning));
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      final c = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichStartWasCalled = true)),
        ingestControllerProvider.overrideWith(() => ingest),
      ]);
      addTearDown(c.dispose);
      seedPendingPhoto();
      final notifier = c.read(pipelineControllerProvider.notifier);
      await notifier.requestManualRetry();
      expect(enrichStartWasCalled, isFalse);

      // 扫描完成（终态 done），消费排队。
      ingest.publishDone();
      try {
        await notifier.runAfterIngest();
      } catch (_) {
        // enrich 已被调用即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: '排队的重试必须在摄入完成后被消费执行');
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse,
          reason: '消费后旗标清零');

      // 重复完成事件不会再消费排队：旗标已清，后续走普通自动触发链
      // （行为与无排队时一致，不属于「排队的 force 跑第二次」）。
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse);
      final second = await notifier.runAfterIngest();
      expect(second, isTrue,
          reason: '无排队时 runAfterIngest 仍等同普通 runIfNeeded（行为不变）');
    });

    test('⑥ 回归锁：非扫描态 requestManualRetry 直接 force 起跑（不排队）',
        () async {
      final c = makeContainer(
          ingestState: const IngestState(phase: IngestPhase.idle));
      addTearDown(c.dispose);
      seedPendingPhoto();
      try {
        await c
            .read(pipelineControllerProvider.notifier)
            .requestManualRetry();
      } catch (_) {
        // 同 ③：enrich 已被调用即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: '非扫描态手动重试必须立即执行（行为不变）');
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse,
          reason: '非扫描态不起排队旗标');
    });

    // T5r3 MAJOR 回归：取消终态同时触发两条消费链（album_page done 监听
    // 的 runAfterIngest + startFullScan finally 的 scan-terminal 兜底）时，
    // 两个消费者都在 startupGate 等待；被门拒绝的败者不得清掉胜者的取消
    // 豁免旗标，否则被放行的补跑会被「扫描已取消，跳过自动 enrich」吞掉。
    test('⑦b fix round 3：取消终态双消费者并发 → 排队重试真跑且只跑一次',
        () async {
      final ingest =
          _MutableIngest(const IngestState(phase: IngestPhase.scanning));
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      final c = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichStartWasCalled = true)),
        ingestControllerProvider.overrideWith(() => ingest),
      ]);
      addTearDown(() {
        PipelineController.resetStartupGate();
        c.dispose();
      });
      seedPendingPhoto();
      final notifier = c.read(pipelineControllerProvider.notifier);
      expect(await notifier.requestManualRetry(), ManualRetryOutcome.queued);

      // 可控启动门：两个消费者都越过 _pipelineStarting 判据后停在 await gate，
      // 门释放后先到者拿走旗标豁免、后到者被 _inFlight 挡回。
      final gate = Completer<void>();
      PipelineController.startupGate = gate.future;
      ingest.publishCancelled();
      final afterIngest = notifier.runAfterIngest();
      final scanTerminal = notifier.consumeQueuedRetryOnScanTerminal();
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await Future.wait([afterIngest, scanTerminal]);

      expect(enrichStartWasCalled, isTrue,
          reason: '双消费者并发时排队的取消扫描重试必须真跑，不能静默丢弃');
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse,
          reason: '胜者放行后旗标清零');
    });

    test('⑦ 取消终态：排队补跑真执行（不再被取消门吞掉），重复终态不双跑',
        () async {
      final ingest = _MutableIngest(const IngestState(phase: IngestPhase.scanning));
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      final c = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichStartWasCalled = true)),
        ingestControllerProvider.overrideWith(() => ingest),
      ]);
      addTearDown(c.dispose);
      seedPendingPhoto();
      final notifier = c.read(pipelineControllerProvider.notifier);
      expect(await notifier.requestManualRetry(), ManualRetryOutcome.queued,
          reason: '排队与真跑/没跑三态必须可区分（fix round 1 MINOR）');

      ingest.publishCancelled();
      // 模拟 scan 异常终态兜底消费（album_page 的 done 监听不会触发）。
      await notifier.consumeQueuedRetryOnScanTerminal();
      expect(enrichStartWasCalled, isTrue,
          reason: '取消扫描退让后排队补跑必须真跑，不能只清旗标');
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse);

      enrichStartWasCalled = false;
      await notifier.consumeQueuedRetryOnScanTerminal();
      expect(enrichStartWasCalled, isFalse, reason: '重复终态不双跑');
    });

    test('⑨ fix round 2：终态 resync 抢先置 syncing → 排队重试顺延且不丢',
        () async {
      final ingest =
          _MutableIngest(const IngestState(phase: IngestPhase.scanning));
      SharedPreferences.setMockInitialValues({
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      final c = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichStartWasCalled = true)),
        ingestControllerProvider.overrideWith(() => ingest),
      ]);
      addTearDown(c.dispose);
      seedPendingPhoto();
      final notifier = c.read(pipelineControllerProvider.notifier);
      expect(await notifier.requestManualRetry(), ManualRetryOutcome.queued);

      // 现场序列：ingest finally 的 resync 先同步置 syncing，终态消费紧随其后。
      ingest.publishDoneWithResync();
      await notifier.consumeQueuedRetryOnScanTerminal();
      expect(enrichStartWasCalled, isFalse,
          reason: 'syncing 未结束时消费必须被摄入门挡回（不与同步并发）');
      expect(c.read(pipelineControllerProvider).retryQueued, isTrue,
          reason: '被挡回的排队重试不得提前清旗标（fix round 2 MAJOR 的根因）');

      // resync 收尾（syncing 复位）后同类完成事件再消费：真跑一次并清旗标。
      ingest.publishSyncIdle();
      try {
        await notifier.runAfterIngest();
      } catch (_) {
        // 平台通道缺失时 enrich 之后的阶段可能抛：enrich 被拉起即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: 'sync 收尾后必须补跑用户显式重试，不能静默丢弃');
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse,
          reason: '真正起跑后旗标清零');

      // 旗标已清：后续自动轮不再走 force 补跑（真实管线仍可自动跑，
      // 是否起跑由 todo 与暂停门决定，不属于「排队重试双跑」）。
      expect(c.read(pipelineControllerProvider).retryQueued, isFalse);
    });

    test('⑧ 非扫描态返回值三态：真跑 ran / busy 或 noop notRun', () async {
      final c = makeContainer(
          ingestState: const IngestState(phase: IngestPhase.idle));
      addTearDown(c.dispose);
      // 空库无 todo：明确 notRun 而非谎报成功。
      expect(await c.read(pipelineControllerProvider.notifier).requestManualRetry(),
          ManualRetryOutcome.notRun);
      seedPendingPhoto();
      expect(await c.read(pipelineControllerProvider.notifier).requestManualRetry(),
          ManualRetryOutcome.ran,
          reason: '有 todo 且真跑必须返回 ran');
    });
  });
}
