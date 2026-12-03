/// T21：扫描取消残留门的过期语义。
///
/// 缺陷背景：lastResult.cancelled 是纯内存态且 copyWith 原本清不掉，
/// 一次取消曾让本进程此后每次 runIfNeeded 都早退（已提交照片永远等不到
/// 向量）。修复=过期点二处：onAppResumed（回前台清除）+ 新扫描启动
/// （fresh-state 归零 lastResult）；取消当轮的即时保护（T6）不变。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart'
    show MediaScanner, ScanResult;
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart' show testPhotoMeta;
import '../../helpers/ui_kit.dart' show scanContainer;

const _cancelledResult = ScanResult(
  processed: 100,
  skipped: 10,
  removed: 0,
  cancelled: true,
);

/// 记录 start() 调用的 enrich 替身（pipeline_gate_test 同型）。
class _EnrichStartSpy extends EnrichController {
  final void Function() onCallStart;
  _EnrichStartSpy(this.onCallStart);

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    onCallStart();
    return [];
  }
}

/// 固定初始态的 ingest 替身（pipeline_gate_test 的 IngestControllerTest 同型）。
class _StubIngestController extends IngestController {
  final IngestState initialState;
  _StubIngestController(this.initialState);

  @override
  IngestState build() => initialState;
}

/// 首轮取消、次轮正常的扫描替身（ingest_cancel_test 的 fake 同型简化）。
class _ResidualScanner implements MediaScanner {
  int calls = 0;

  @override
  Future<ScanResult> fullScan({
    bool forceAbsent = false,
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
  }) async {
    calls++;
    if (calls == 1) return _cancelledResult;
    return const ScanResult(processed: 8, skipped: 0, removed: 0);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('T21: IngestState.copyWith clearLastResult 语义', () {
    const base = IngestState(
      phase: IngestPhase.done,
      lastResult: _cancelledResult,
    );

    test('① clearLastResult: true 显式清空 lastResult（其余字段保留）', () {
      final cleared = base.copyWith(clearLastResult: true);
      expect(cleared.lastResult, isNull);
      expect(cleared.phase, IngestPhase.done);
      expect(cleared.cancelRequested, base.cancelRequested);
    });

    test('② 默认 copyWith（不传 flag）保留 lastResult（回归锁）', () {
      final copied = base.copyWith();
      expect(copied.lastResult?.cancelled, isTrue);
    });
  });

  group('T21: 取消残留门过期（回前台清除）', () {
    late File dbFile;
    late AppDatabase db;
    late bool enrichStartWasCalled;
    Directory? tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('cancel_residual_gate');
      // N2 绊线：取消残留门云端夹具使用真实库名，保留全部原断言。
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
      // 与 pipeline_gate_test T12 组同型——保证「若门不挡，enrich 必被调用」。
      final thumbFile = File('${dbFile.parent.path}/thumb_p1.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumbFile.path));
    }

    test('③ 缺陷主测：取消残留 + 回前台 → runIfNeeded 不再被历史取消挡住',
        () async {
      final c = makeContainer(
          ingestState: const IngestState(
        phase: IngestPhase.done,
        lastResult: _cancelledResult,
      ));
      addTearDown(c.dispose);
      seedPendingPhoto();

      // 回前台：清除历史取消残留（HEAD 上无此清除——本测在 HEAD 必红）。
      await c.read(ingestControllerProvider.notifier).onAppResumed();
      expect(c.read(ingestControllerProvider).lastResult, isNull,
          reason: 'onAppResumed 应清除历史取消残留');

      try {
        await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      } catch (_) {
        // 测试环境无平台通道：enrich 之后的阶段可能抛——enrich 已被调用即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: '取消已过期（回前台），runIfNeeded 不应再被挡住');
    });

    test('④ 取消当轮（未回前台）→ runIfNeeded 仍被挡（T6 保护保留，回归锁）',
        () async {
      final c = makeContainer(
          ingestState: const IngestState(
        phase: IngestPhase.done,
        lastResult: _cancelledResult,
      ));
      addTearDown(c.dispose);
      seedPendingPhoto();

      final result = await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      expect(result, isFalse,
          reason: '取消当轮 runIfNeeded 必须早退（库半截，T6 语义）');
      expect(enrichStartWasCalled, isFalse);
    });
  });

  group('T21: 新扫描启动即过期（fresh-state 归零 lastResult）', () {
    Directory? tmpDir;
    late AppDatabase db;
    late Directory thumbs;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('cancel_residual_scan');
      db = AppDatabase.openAt(File('${tmpDir!.path}/a.db'));
      thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
    });

    tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

    test('⑤ 取消后新开扫描：扫描中 lastResult 即为 null（门无标记可读），'
        '完成后 cancelled=false', () async {
      final s = _ResidualScanner();
      final c = scanContainer(db, thumbs, s);
      addTearDown(c.dispose);
      await Future<void>.delayed(Duration.zero);

      final notifier = c.read(ingestControllerProvider.notifier);
      await notifier.startFullScan(); // 第一轮：取消终态
      expect(c.read(ingestControllerProvider).phase, IngestPhase.done);
      expect(c.read(ingestControllerProvider).lastResult?.cancelled, isTrue);

      // 第二轮启动：fresh-state 归零 lastResult——取消门不会被历史取消预挡。
      final f2 = notifier.startFullScan();
      expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning);
      expect(c.read(ingestControllerProvider).lastResult, isNull,
          reason: '新扫描的 fresh-state 必须归零 lastResult（T21 过期点二）');
      await f2;
      expect(c.read(ingestControllerProvider).lastResult?.cancelled, isFalse);
    });
  });
}
