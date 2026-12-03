/// race-lens F6/F7（2026-11-10）：全量扫描入口的双写手守卫。
///
/// F6：增量同步不写 phase，只靠 `_syncing` 自证——startFullScan 不查它，
///     增量枚举途中点全量扫描会两路并发处理同一新资产（裸 writeAsBytes
///     缩略图无原子 rename → 撕裂 JPEG）。
/// F7：扫描页级 upsert 复用事务开始时的旧 phash/dhash 快照，与启动迁移
///     （重算 tall 行基准）并发会把新值回退成旧基准，而迁移只跑一次
///     （旗标），该行此后永久跨基准漏配——须等同一个 startupGate。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import 'package:shared_preferences/shared_preferences.dart';
import '../../helpers/ui_kit.dart' show scanContainer;

/// 可挂起的 scanner：diff 悬挂在 [hold] 上，模拟大库枚举中的增量同步。
class _HangingScanner implements MediaScanner {
  _HangingScanner(this.hold);
  final Completer<void> hold;
  int fullScanCalls = 0;
  int diffEntries = 0;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    diffEntries++;
    await hold.future;
    return (<String>{}, <String>{}, <String>{});
  }

  @override
  Future<ScanResult> fullScan(
      {void Function(int, int)? onProgress,
        bool forceAbsent = false,
      void Function(int)? onPageCommit,
      bool Function()? isCancelled}) async {
    fullScanCalls++;
    return const ScanResult(processed: 0, skipped: 0, removed: 0);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_race_guards');
    db = AppDatabase.openAt(File('${tmpDir!.path}/a.db'));
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
    // onAppResumed 实时查平台权限：mock 授予（枚举序 1=granted）。
    const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async =>
            call.method == 'checkPermissionStatus' ? 1 : null);
    PipelineController.resetStartupGate();
  });

  tearDown(() {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            null);
    PipelineController.resetStartupGate();
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('F6：增量同步进行中，startFullScan 不得并发起跑', () async {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final hold = Completer<void>();
    final s = _HangingScanner(hold);
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    // 注入同步调度器，让 onAppResumed 立即启动增量同步（绕过 post-frame 延迟）
    notifier.setPostFrameSchedulerForTesting((cb) => cb());

    // 起增量（悬挂在 diff 枚举中），再点全量扫描。
    notifier.onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await notifier.startFullScan();
    expect(s.fullScanCalls, 0,
        reason: '增量枚举途中并发全量扫描=同一新资产双预处理器，'
            '缩略图裸写可撕裂');

    hold.complete();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  });

  test('审计 240/241（2026-11-13）：占用中的显式扫描排队不丢，'
      '增量结束后自动开扫', () async {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final hold = Completer<void>();
    final s = _HangingScanner(hold);
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    // 注入同步调度器，让 onAppResumed 立即启动增量同步（绕过 post-frame 延迟）
    notifier.setPostFrameSchedulerForTesting((cb) => cb());

    // 起增量（悬挂在 diff 枚举中），点全量扫描 → 排队（不并发、不丢弃）。
    notifier.onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await notifier.startFullScan();
    expect(s.fullScanCalls, 0, reason: '占用中不得并发起跑（F6 语义不变）');
    expect(c.read(ingestControllerProvider).phase, IngestPhase.idle,
        reason: '排队阶段相位不动，避免与增量并行处理同一资产');

    // 增量放行 → 排队的扫描自动开跑，用户的点击不丢失。
    hold.complete();
    var started = false;
    for (var i = 0; i < 50 && !started; i++) {
      started = s.fullScanCalls > 0;
      await Future<void>.delayed(Duration.zero);
    }
    expect(started, isTrue, reason: '240：同步占用结束后排队的显式扫描必须开扫');
    var done = false;
    for (var i = 0; i < 50 && !done; i++) {
      done = c.read(ingestControllerProvider).phase == IngestPhase.done;
      await Future<void>.delayed(Duration.zero);
    }
    expect(done, isTrue);
  });

  test('T1 复审 M1（2026-11-15）：guard 通过后同步置位 syncing，'
      'DB 读取窗内第二个增量被挡不丢', () async {
    // 修前形态：guard 检查与 _syncing 置位之间夹着空库判定 DB 读取（await）
    // ——第二个调用者在窗内同样过 guard，双跑增量（双 preprocessor 处理
    // 同一新资产，撕裂 JPEG 灾害类，见 F6）。判别点：ensureAutoSync 同步
    // 进入 _syncIncremental，首个 await 前 syncing 必须已置位（修前此刻
    // 仍为 false，测试恒红）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final hold = Completer<void>();
    final s = _HangingScanner(hold);
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    // 注入同步调度器，让 onAppResumed 立即启动增量同步（绕过 post-frame 延迟）
    notifier.setPostFrameSchedulerForTesting((cb) => cb());

    // A：同步过 guard → 置位 → 挂在首个 await（空库判定 DB 读取）。
    notifier.ensureAutoSync();
    expect(c.read(ingestControllerProvider).syncing, isTrue,
        reason: 'M1：guard 通过后必须背靠背置位 syncing（先于任何 await）');

    // B：权限解析后进 guard，此时 A 持旗 → 挡下（挂 _resyncPending）。
    notifier.onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // A 枚举放行跑完本轮 → 轮末补跑 B 挂起的请求（审计 241 不丢语义）。
    hold.complete();
    var drained = false;
    for (var i = 0; i < 50 && !drained; i++) {
      drained = s.diffEntries >= 2 &&
          c.read(ingestControllerProvider).syncing == false;
      await Future<void>.delayed(Duration.zero);
    }
    expect(drained, isTrue);
    expect(s.diffEntries, 2,
        reason: '恰两轮串行（A 本轮 + B 挂起补跑）；B 被挡不丢，'
            'M1 并发本身由上方同步置位断言判别');
    expect(c.read(ingestControllerProvider).syncing, isFalse);
  });

  test('F7：startupGate 未完成前 startFullScan 不碰扫描面；完成后放行',
      () async {
    final gate = Completer<void>();
    PipelineController.startupGate = gate.future;
    final s = _HangingScanner(Completer<void>()..complete());
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    final run = notifier.startFullScan();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(s.fullScanCalls, 0, reason: '迁移未完成前扫描不得开跑（phash 基准回退窗）');
    gate.complete();
    await run;
    expect(s.fullScanCalls, 1, reason: '门闸放行后扫描照常执行');
  });

  test('F7 负例：门闸失败不永久挡住扫描', () async {
    PipelineController.startupGate = Future<void>.error(StateError('boom'));
    await PipelineController.startupGate!.catchError((_) {});
    final s = _HangingScanner(Completer<void>()..complete());
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    await c.read(ingestControllerProvider.notifier).startFullScan();
    expect(s.fullScanCalls, 1, reason: '迁移失败不该把用户的手动扫描挡死');
  });

  test('H2：启动门未放行前 phase 已是 scanning（用户点扫描立刻看到进度条）',
      () async {
    final gate = Completer<void>();
    PipelineController.startupGate = gate.future;
    final s = _HangingScanner(Completer<void>()..complete());
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    final run = notifier.startFullScan();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning,
        reason: 'H2：点扫描后立刻 scanning，不再等门（旧行为=idle 1-3s 无反馈）');

    gate.complete();
    await run;
    expect(s.fullScanCalls, 1, reason: '门闸放行后扫描照常执行');
  });

  test('H2：准备期点取消 → 不开扫，落取消终态', () async {
    final gate = Completer<void>();
    PipelineController.startupGate = gate.future;
    final s = _HangingScanner(Completer<void>()..complete());
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    final run = notifier.startFullScan();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning);

    notifier.requestCancel();
    gate.complete();
    await run;

    expect(s.fullScanCalls, 0,
        reason: 'H2：准备期取消必须拦住扫描（用户明确不要扫了）');
    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.done);
    expect(st.lastResult?.cancelled, isTrue);
    expect(st.cancelRequested, isFalse,
        reason: '取消终态清除 cancelRequested（与正常取消路径同语义）');
  });
}
