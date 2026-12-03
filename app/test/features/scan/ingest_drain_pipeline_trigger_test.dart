/// scanbar-ux T2（2026-11-15）：增量同步收尾的饿死补救。
///
/// 此前管线只靠外部触发（进页/回前台/done 监听）——摄入门（同批 T2）挡掉
/// 的自动轮会悬空到下次外部触发才接续。修复=_syncIncremental 收尾段
/// （无排队工作分支）补一次 runIfNeeded()。执行点在 syncing 复位（finally）
/// 之后，不会被中央摄入门挡回；排队分支（_scanQueued/_resyncPending）优先
/// 级不变——排队的全量扫描由既有 done 通道接续，不重复补触发。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

/// 空 diff 的 scanner：可选 hold 悬挂枚举（排队分支测试用）。
class _FakeScanner implements MediaScanner {
  _FakeScanner([Completer<void>? hold]) : _hold = hold;
  final Completer<void>? _hold;
  int fullScanCalls = 0;
  int diffEntries = 0;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    diffEntries++;
    if (_hold != null) await _hold.future;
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

/// 抛错的全量扫描替身：构造 scan error 终态（不产生 done 事件）。
class _FailingScanner implements MediaScanner {
  int fullScanCalls = 0;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async =>
      (<String>{}, <String>{}, <String>{});

  @override
  Future<ScanResult> fullScan({
    void Function(int, int)? onProgress,
    bool forceAbsent = false,
    void Function(int)? onPageCommit,
    bool Function()? isCancelled,
  }) async {
    fullScanCalls++;
    throw StateError('scan failed');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 只计 runIfNeeded 调用数的管线替身（不打真管线）。
class _RunIfNeededSpy extends PipelineController {
  int calls = 0;
  int forced = 0;

  @override
  Future<ManualRetryOutcome> requestManualRetry() async {
    if (PipelineController.retryNeedsQueue(ref.read(ingestControllerProvider))) {
      state = state.copyWith(retryQueued: true);
      return ManualRetryOutcome.queued;
    }
    forced++;
    return ManualRetryOutcome.ran;
  }

  @override
  Future<bool> runIfNeeded({bool force = false}) async {
    calls++;
    if (force) forced++;
    // 替身须与真管线的「真开跑」语义一致：旗标只在放行后清除。
    if (force && state.retryQueued) {
      state = state.copyWith(retryQueued: false);
    }
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_drain_trigger');
    db = AppDatabase.openAt(File('${tmpDir!.path}/a.db'));
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
    // onAppResumed 实时查平台权限：mock 授予（ingest_race_guards_test 同型）。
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

  ProviderContainer makeContainer(MediaScanner scanner, _RunIfNeededSpy spy) {
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => thumbs),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController(PermissionState.granted)),
      mediaScannerFactoryProvider.overrideWithValue((db, thumbs) => scanner),
      pipelineControllerProvider.overrideWith(() => spy),
    ]);
  }

  void seedNonEmptyLibrary() {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
  }

  test('① 增量同步正常收尾 → 补触发 runIfNeeded 恰一次', () async {
    seedNonEmptyLibrary();
    final s = _FakeScanner();
    final spy = _RunIfNeededSpy();
    final c = makeContainer(s, spy);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    notifier.ensureAutoSync();
    var drained = false;
    for (var i = 0; i < 50 && !drained; i++) {
      drained =
          spy.calls >= 1 && c.read(ingestControllerProvider).syncing == false;
      await Future<void>.delayed(Duration.zero);
    }
    expect(drained, isTrue, reason: '增量收尾必须补触发管线（饿死补救——摄入门'
        '挡掉的自动轮不再悬空等下次外部触发）');
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(spy.calls, 1, reason: '一轮同步收尾恰补触发一次（不得重复触发）');
  });

  test('② 收尾时有排队扫描 → 走排队分支开扫，不补触发 runIfNeeded', () async {
    seedNonEmptyLibrary();
    final hold = Completer<void>();
    final s = _FakeScanner(hold);
    final spy = _RunIfNeededSpy();
    final c = makeContainer(s, spy);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    // 增量悬挂在 diff 枚举中，点全量扫描 → 排队（审计 240 语义）。
    notifier.ensureAutoSync();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await notifier.startFullScan();
    expect(s.fullScanCalls, 0, reason: '占用中不得并发起跑（F6 语义不变）');

    // 增量放行 → 收尾走排队分支：全量开扫，runIfNeeded 不补触发。
    hold.complete();
    var scanned = false;
    for (var i = 0; i < 50 && !scanned; i++) {
      scanned = s.fullScanCalls > 0;
      await Future<void>.delayed(Duration.zero);
    }
    expect(scanned, isTrue, reason: '排队的显式扫描照常开扫（审计 240 语义不变）');
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(spy.calls, 0, reason: '排队分支接管时不得再补触发管线'
        '（全量 done 由既有通道接续，避免双触发）');
  });

  test('③ 扫描 error 终态：排队的手动重试由终态兜底恰好执行一次', () async {
    // MAJOR fix round 1：scan error 不落 done，album_page 监听够不到；
    // 原实现旗标永久悬空+界面一直显示「已排队」。
    final s = _FailingScanner();
    final spy = _RunIfNeededSpy();
    final c = makeContainer(s, spy);
    addTearDown(c.dispose);
    final notifier = c.read(ingestControllerProvider.notifier);

    final scan = notifier.startFullScan();
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning);
    await c.read(pipelineControllerProvider.notifier).requestManualRetry();
    expect(c.read(pipelineControllerProvider).retryQueued, isTrue);
    expect(spy.forced, 0, reason: '扫描中排队绝不能并发起跑');

    await scan;
    expect(c.read(ingestControllerProvider).phase, IngestPhase.error);
    expect(spy.forced, 1, reason: '扫描失败终态必须兜底消费排队重试');
    expect(c.read(pipelineControllerProvider).retryQueued, isFalse,
        reason: '消费后旗标清零，界面不再显示「已排队」');
  });
}
