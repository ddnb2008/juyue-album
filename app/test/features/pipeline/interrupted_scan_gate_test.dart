/// H3（2026-11-10 手测）：清后台重进直接 enrich 残缺库——上次扫描被杀后
/// interrupted=true，此时应等用户点「继续扫描」，不自动开跑管线。
///
/// 缺陷背景：runIfNeeded 只查 lastResult?.cancelled（:512-516），不查
/// ingest interrupted 标志 → 照片已在 DB（残缺库）⇒ 管线自动开跑 enrich。
/// 用户感受=「跳过了扫描这步」。
///
/// 修复：runIfNeeded 在读 cancelled 之前先判 interrupted==true → 早退。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart' show testPhotoMeta;

/// 记录 start() 调用的 enrich 替身（pipeline_gate_test/cancel_residual_gate_test 同型）。
class _EnrichStartSpy extends EnrichController {
  final void Function() onCallStart;
  _EnrichStartSpy(this.onCallStart);

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    onCallStart();
    return [];
  }
}

/// 固定初始态的 ingest 替身（cancel_residual_gate_test 同型）。
class _StubIngestController extends IngestController {
  final IngestState initialState;
  _StubIngestController(this.initialState);

  @override
  IngestState build() => initialState;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('H3: 扫描被中断 → runIfNeeded 不自动开跑', () {
    late File dbFile;
    Directory? tmpDir;
    late AppDatabase db;
    late bool enrichStartWasCalled;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('interrupted_scan_gate');
      // N2 绊线：中断门的云端夹具采用真实库名，断言与场景不变。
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
      // 与 pipeline_gate_test/cancel_residual_gate_test 同型——保证「若门不挡，enrich 必被调用」。
      final thumbFile = File('${dbFile.parent.path}/thumb_p1.jpg');
      thumbFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumbFile.path));
    }

    test('① 缺陷主测：interrupted=true → runIfNeeded 不自动开跑（enrich 不被调用）',
        () async {
      final c = makeContainer(
          ingestState: const IngestState(
        phase: IngestPhase.idle,
        interrupted: true,
      ));
      addTearDown(c.dispose);
      seedPendingPhoto();

      final result = await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      expect(result, isFalse,
          reason: 'interrupted=true 时 runIfNeeded 必须早退（等用户续扫）');
      expect(enrichStartWasCalled, isFalse,
          reason: 'interrupted=true 时 enrich 绝不能被自动调用');
    });

    test('② 回归锁：interrupted=false → runIfNeeded 照常自动开跑（enrich 被调用）',
        () async {
      final c = makeContainer(
          ingestState: const IngestState(
        phase: IngestPhase.done,
        interrupted: false,
      ));
      addTearDown(c.dispose);
      seedPendingPhoto();

      try {
        await c.read(pipelineControllerProvider.notifier).runIfNeeded();
      } catch (_) {
        // 测试环境无平台通道：enrich 之后的阶段可能抛——enrich 已被调用即达判定。
      }
      expect(enrichStartWasCalled, isTrue,
          reason: 'interrupted=false 时 runIfNeeded 必须照常自动开跑（回归锁）');
    });
  });
}
