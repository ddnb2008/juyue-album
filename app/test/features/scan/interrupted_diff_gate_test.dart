/// T2（2026-11-21）：可信增量 diff 对被杀扫描缺页/零新增轮的对账收口。
///
/// 既有语义保留：okIngested>0 已能清中断态（ingest_auto_sync_test 锁）。
/// 本文件锁三类扩展：零新增可信 diff 也清；不可信/部分入库不清；
/// 准备期主动取消的中断不得被自动 diff 偷清。管线真开跑用 enrich spy 验，
/// 不只验布尔翻转；管线替身只做入口门与 enrich 调用，不走网络/重聚链。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart' show testPhotoMeta;
import '../../helpers/ui_kit.dart' show FakePermissionController;

class _DiffScanner implements MediaScanner {
  _DiffScanner({
    required this.added,
    required this.okIngested,
    this.trusted = true,
    this.missing = const <String>{},
  });

  final Set<String> added;
  final int okIngested;
  final bool trusted;
  final Set<String> missing;

  @override
  bool enumerationTrustworthy(Iterable<String> seen) => trusted;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async =>
      (added, missing, <String>{'seed', ...added});

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    for (var i = 1; i <= okIngested; i++) {
      onCommit?.call(i);
    }
    return okIngested;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _EnrichStartSpy extends EnrichController {
  _EnrichStartSpy(this.calls);
  final List<int> calls;

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    calls.add(1);
    return <String>[];
  }
}

/// 真实 IngestController + 固定初始快照：私钥 _syncIncremental 仍由继承的
/// runIncrementalNow 调用，测试只钉住「被杀扫描残留」/取消态的起点。
class _SeededIngest extends IngestController {
  _SeededIngest(this.seed);
  final IngestState seed;

  @override
  IngestState build() => seed;
}

/// 管线替身：保留 H3/取消/忙碌三道门与 runAfterIngest 真调用链，
/// 只把重聚/enrich 之后的网络重阶段换成 phase 写点，避免测试外联。
class _GatePipeline extends PipelineController {
  @override
  Future<bool> runIfNeeded({bool force = false}) async {
    final ingest = ref.read(ingestControllerProvider);
    if (ingest.phase == IngestPhase.scanning || ingest.syncing) return false;
    if (ingest.interrupted) return false;
    if (ingest.lastResult?.cancelled == true && !state.retryQueued) return false;
    state = const PipelineState(phase: PipelinePhase.running, stage: 'enrich');
    await ref.read(enrichControllerProvider.notifier).start();
    state = const PipelineState(phase: PipelinePhase.done, stage: 'enrich');
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const scanFlag = 'scan_in_progress';
  late AppDatabase db;
  late Directory thumbs;
  late List<int> enrichCalls;
  Directory? tmpDir;

  IngestState interruptedSeed({ScanResult? lastResult}) => IngestState(
        phase: IngestPhase.done,
        reconciled: true,
        interrupted: true,
        hasLibrary: true,
        lastResult: lastResult,
      );

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('interrupted_diff_gate');
    db = AppDatabase.openAt(File('${tmpDir!.path}/album.db'));
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
    enrichCalls = <int>[];
    SharedPreferences.setMockInitialValues(<String, Object>{scanFlag: true});
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  ProviderContainer makeContainer(
    _DiffScanner scanner, {
    required IngestState initialIngest,
  }) =>
      ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        thumbsDirProvider.overrideWith((ref) async => thumbs),
        permissionControllerProvider
            .overrideWith(() => FakePermissionController(PermissionState.granted)),
        mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
        ingestControllerProvider.overrideWith(() => _SeededIngest(initialIngest)),
        pipelineControllerProvider.overrideWith(_GatePipeline.new),
        enrichControllerProvider.overrideWith(() => _EnrichStartSpy(enrichCalls)),
      ]);

  void seedPendingPhoto() {
    final thumb = File('${tmpDir!.path}/thumb_seed.jpg')
      ..writeAsBytesSync(<int>[0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(testPhotoMeta('seed', thumbPath: thumb.path));
  }

  Future<void> waitSyncDone(ProviderContainer c) async {
    for (var i = 0; i < 100; i++) {
      if (!c.read(ingestControllerProvider).syncing) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('增量同步未在预期帧内收尾');
  }

  Future<void> waitEnrich(int count) async {
    for (var i = 0; i < 30 && enrichCalls.length < count; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  group('可信 diff 对账收口', () {
    test('被杀缺页回补：added 全成功 → interrupted 双通道清零且管线真开跑',
        () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{'miss1', 'miss2'}, okIngested: 2),
        initialIngest: interruptedSeed(),
      );
      addTearDown(c.dispose);
      expect(c.read(ingestControllerProvider).interrupted, isTrue);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      final st = c.read(ingestControllerProvider);
      expect(st.interrupted, isFalse);
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isFalse);
      expect(enrichCalls, hasLength(1),
          reason: '清门后既有 runAfterIngest 必须真开跑管线');
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.done);
    });

    test('零 added 可信 diff → 清门且管线真开跑（T2 新路径）', () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{}, okIngested: 0),
        initialIngest: interruptedSeed(),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isFalse);
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isFalse);
      expect(enrichCalls, hasLength(1));
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.done);
    });

    test('不可信枚举：不清门，SP 不动，CTA 保留', () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(
            added: <String>{'miss1'}, okIngested: 1, trusted: false),
        initialIngest: interruptedSeed(),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isTrue);
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isTrue);
      expect(enrichCalls, isEmpty);
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.idle);
    });

    test('部分入库失败：不清门，SP 不动，CTA 保留', () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{'miss1', 'miss2'}, okIngested: 1),
        initialIngest: interruptedSeed(),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isTrue);
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isTrue);
      expect(enrichCalls, isEmpty);
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.idle);
    });

    test('准备期取消：后续可信 diff 不得偷清中断态', () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{}, okIngested: 0),
        initialIngest: interruptedSeed(
          lastResult: const ScanResult(
            processed: 0,
            skipped: 0,
            removed: 0,
            cancelled: true,
            cancelCause: ScanCancelCause.cancelledBeforeStart,
          ),
        ),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isTrue,
          reason: '准备期取消是主动放弃扫描，不应被零新增 diff 自动清掉');
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isTrue);
      expect(enrichCalls, isEmpty);
    });

    test('C 类取消与中断同清：可信 diff 补齐后取消门不再挡管线', () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{}, okIngested: 0),
        initialIngest: interruptedSeed(
          lastResult: const ScanResult(
            processed: 3,
            skipped: 0,
            removed: 0,
            cancelled: true,
            cancelCause: ScanCancelCause.interrupted,
          ),
        ),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      final st = c.read(ingestControllerProvider);
      expect(st.interrupted, isFalse);
      expect(st.lastResult?.cancelled, isNot(true),
          reason: '中断已由可信 diff 补齐后，取消门不得继续阻挡管线');
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isFalse);
      expect(enrichCalls, hasLength(1));
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.done);
    });

    test('fusedThisRound=true 拦清门：本轮熔断不得清中断态', () async {
      seedPendingPhoto();
      // 10 张活照片，missing 2 张 > 15% 阈值 → shouldFuseMassRemoval=true → fusedThisRound=true
      for (var i = 0; i < 9; i++) {
        final thumb = File('${tmpDir!.path}/thumb_live$i.jpg')
          ..writeAsBytesSync(<int>[0xFF, 0xD8, 0xFF, 0xE0]);
        db.photoMeta.upsert(testPhotoMeta('live$i', thumbPath: thumb.path));
      }
      final c = makeContainer(
        _DiffScanner(
          added: <String>{},
          okIngested: 0,
          missing: <String>{'missing1', 'missing2'},
        ),
        initialIngest: interruptedSeed(),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isTrue,
          reason: 'fusedThisRound=true 必须拦清门');
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isTrue,
          reason: 'SP 标志不得被熔断轮清掉');
      expect(enrichCalls, isEmpty,
          reason: '熔断轮不得驱动管线');
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.idle);
    });

    test('lastResult.fused=true 拦清门：前轮熔断终态在屏时后续可信 diff 不得偷清',
        () async {
      seedPendingPhoto();
      final c = makeContainer(
        _DiffScanner(added: <String>{}, okIngested: 0),
        initialIngest: interruptedSeed(
          lastResult: const ScanResult(
            processed: 0,
            skipped: 0,
            removed: 0,
            fused: true,
            fusedMissingCount: 5,
          ),
        ),
      );
      addTearDown(c.dispose);

      c.read(ingestControllerProvider.notifier).runIncrementalNow();
      await waitSyncDone(c);
      await waitEnrich(1);

      expect(c.read(ingestControllerProvider).interrupted, isTrue,
          reason: 'lastResult.fused=true 必须拦清门');
      expect((await SharedPreferences.getInstance()).getBool(scanFlag), isTrue,
          reason: 'SP 标志不得被后续 diff 清掉');
      expect(enrichCalls, isEmpty,
          reason: '熔断终态在屏时管线不得开跑');
      expect(c.read(pipelineControllerProvider).phase, PipelinePhase.idle);
    });
  });
}
