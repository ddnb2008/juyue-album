// T4（P0-4）：峰值内存有界控制锁。
// 证据：`.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`
// enrich Native Heap 204,215→595,601 KB / 48 worker 期 75 次 NativeAlloc GC /
// 6 条 A2 增量重建；峰 641,827 KB（ocr）、1,120,836 KB（vectorize）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_budget.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart'
    show CompressFormat;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('预算纯函数（§8.1）', () {
    test('0.3MB 上传 +1MiB 响应 → 24 路；25MB 大件 → 1 路', () {
      const mib = 1024 * 1024;
      expect(
          maxAdmissions(
              budgetBytes: 32 * mib,
              costBytes: 300 * 1024 + mib,
              workerCap: 48),
          24);
      expect(
          maxAdmissions(
              budgetBytes: 32 * mib,
              costBytes: 25 * mib + mib,
              workerCap: 48),
          1);
      expect(
          maxAdmissions(
              budgetBytes: 32 * mib,
              costBytes: 10 * mib + mib,
              workerCap: 48),
          2);
      expect(
          maxAdmissions(
              budgetBytes: 32 * mib, costBytes: 0, workerCap: 0),
          0);
      expect(enrichCostBytes(300 * 1024), 300 * 1024 + mib);
    });

    test('常量：32MiB / 1MiB / 2MiB / permit4 / 64MiB；48/ramp 四值不动', () {
      expect(AppConfig.enrichInFlightBudgetBytes, 32 * 1024 * 1024);
      expect(AppConfig.enrichResponseReserveBytes, 1024 * 1024);
      expect(AppConfig.enrichPerPhotoUploadCapBytes, 2 * 1024 * 1024);
      expect(AppConfig.enrichNativeCompressPermits, 4);
      expect(AppConfig.enrichNativeSourceBudgetBytes, 64 * 1024 * 1024);
      expect(AppConfig.enrichConcurrency, 48);
      expect(AppConfig.enrichRampStart, 8);
      expect(AppConfig.enrichRampStep, 8);
      expect(AppConfig.enrichRampIntervalSec, 15);
    });

    test('inSampleSize 幂次：4000→2 / 8000→4 / ≤1280→1', () {
      expect(compressInSampleSize(1280, 1280), 1);
      expect(compressInSampleSize(4000, 1280), 2);
      expect(compressInSampleSize(8000, 1280), 4);
      expect(compressInSampleSize(16383, 1280), 8);
    });

    test('压缩参数 0/90/180/270 四组：尺寸对调 + 显式 rotate', () {
      for (final o in const [0, 90, 180, 270]) {
        final p = compressParams(
            width: 4000, height: 3000, orientation: o, longEdge: 1280);
        expect(p.inSampleSize, 2);
        expect(p.rotate, o);
        final flip = o == 90 || o == 270;
        expect(p.minWidth, flip ? 960 : 1280);
        expect(p.minHeight, flip ? 1280 : 960);
        // 输出尺寸恒为既有 1280 口径（inSampleSize 只降解码内存）。
        expect(p.outWidth, 1280);
        expect(p.outHeight, 960);
      }
      expect(
          compressParams(
                  width: 4000,
                  height: 3000,
                  orientation: 45,
                  longEdge: 1280)
              .rotate,
          0);
    });

    test('MediaStore 度数原样进 compressParams（无 EXIF 头部回退）', () {
      for (final o in const [0, 90, 180, 270, 45]) {
        final p = compressParams(
            width: 4000, height: 3000, orientation: o, longEdge: 1280);
        expect(p.rotate, const {0, 90, 180, 270}.contains(o) ? o : 0);
      }
    });
  });

  group('ByteBudgetGate 有界准入', () {
    test('FIFO 排队 + release 唤醒，inFlight/active 不越界', () async {
      const mib = 1024 * 1024;
      final gate = ByteBudgetGate(budgetBytes: 3 * mib, maxConcurrent: 48);
      expect(await gate.acquire(2 * mib), isTrue);
      expect(gate.inFlight, 2 * mib);
      final second = gate.acquire(2 * mib); // 排队
      expect(gate.waiting, 1);
      expect(gate.active, 1);
      expect(gate.admissibleFor(mib), 1);
      gate.release(2 * mib);
      expect(await second, isTrue);
      expect(gate.inFlight, 2 * mib);
      gate.release(2 * mib);
      expect(gate.inFlight, 0);
      expect(gate.active, 0);
      expect(gate.waiting, 0);
    });

    test('25MB 大件不并发；超预算请求直接拒而不入队死等', () async {
      const mib = 1024 * 1024;
      final gate = ByteBudgetGate(
          budgetBytes: AppConfig.enrichInFlightBudgetBytes, maxConcurrent: 48);
      expect(await gate.acquire(25 * mib + mib), isTrue);
      final next = gate.acquire(25 * mib + mib);
      expect(gate.waiting, 1);
      gate.release(25 * mib + mib);
      expect(await next, isTrue);
      gate.release(25 * mib + mib);
      // 32MiB 预算减 1MiB 响应预留 = 31MiB 单请求硬上限。
      expect(await gate.acquire(31 * mib + 1), isFalse);
      expect(gate.waiting, 0);
      expect(gate.active, 0);
    });

    test('finally 早退（抛错）不漏账：release 后队列照常放行', () async {
      const mib = 1024 * 1024;
      final gate = ByteBudgetGate(budgetBytes: 2 * mib, maxConcurrent: 2);
      final pending = <Future<bool>>[];
      try {
        expect(await gate.acquire(mib), isTrue);
        throw StateError('模拟 5 连败 break / catch 早退');
      } on StateError catch (_) {
        // 生产 catch 分支同样只记 failed，permit 由 finally 兜底。
      } finally {
        gate.release(mib);
      }
      expect(gate.inFlight, 0);
      expect(gate.active, 0);
      for (var i = 0; i < 2; i++) {
        pending.add(gate.acquire(mib));
      }
      expect(await Future.wait(pending), [true, true]);
      for (var i = 0; i < 2; i++) {
        gate.release(mib);
      }
      expect(gate.inFlight, 0);
    });
  });

  group('NativeCompressGate / RebuildDrain', () {
    test('permit=4 + 64MiB 源预算：10MB 源最多 4 份、25MB 源最多 2 份', () async {
      const mib = 1024 * 1024;
      final gate = NativeCompressGate();
      final waiters = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        waiters.add(gate.acquire(10 * mib));
      }
      await Future.delayed(Duration.zero);
      expect(gate.active, 4);
      expect(gate.sourceInFlight, 40 * mib);
      expect(gate.waiting, 2);
      for (var i = 0; i < 4; i++) {
        gate.release(10 * mib);
      }
      await Future.wait(waiters);
      expect(gate.active, 2);
      for (var i = 0; i < 2; i++) {
        gate.release(10 * mib);
      }
      expect(gate.active, 0);

      final big = NativeCompressGate();
      for (var i = 0; i < 3; i++) {
        big.acquire(25 * mib);
      }
      await Future.delayed(Duration.zero);
      expect(big.active, 2);
      expect(big.sourceInFlight, 50 * mib);
      for (var i = 0; i < 2; i++) {
        big.release(25 * mib);
      }
      await Future.delayed(const Duration(milliseconds: 1));
      expect(big.active, 1);
      big.release(25 * mib);
      expect(big.active, 0);
    });

    test('有界排水：每块 ≤2 标记、块间让出、全部标记最终排空', () async {
      final drain = RebuildDrain();
      var runs = 0;
      var maxConcurrent = 0;
      var active = 0;
      Future<void> run() async {
        active++;
        if (active > maxConcurrent) maxConcurrent = active;
        runs++;
        await Future<void>.delayed(Duration.zero);
        active--;
      }

      expect(await drain.drain(run), 0);
      expect(runs, 0);
      for (var i = 0; i < 7; i++) {
        drain.mark();
      }
      expect(drain.pending, isTrue);
      expect(drain.pendingMarks, 7);
      // B 曲线的 7 条标记：4 块，每块 2/2/2/1 次重建，绝不合并成 1 次。
      expect(await drain.drain(run), 2);
      expect(drain.pendingMarks, 5);
      expect(await drain.drain(run), 2);
      expect(drain.pendingMarks, 3);
      var marked = false;
      Future<void> runWithNewMark() async {
        if (!marked) {
          marked = true;
          drain.mark(); // 排水期间新增标记留给下一块，不被本块吞掉
        }
        await run();
      }

      expect(await drain.drain(runWithNewMark), 2);
      expect(drain.pendingMarks, 2);
      expect(await drain.drain(run), 2);
      expect(drain.pending, isFalse);
      expect(runs, 8);
      expect(maxConcurrent, 1, reason: '块内串行、块间让出，无 fire-and-forget 重叠');
      expect(await drain.drain(run), 0);
    });

    test('drain 可配置上限：maxMarksPerDrain=3，7 条标记按 3/3/1 排空', () async {
      final drain = RebuildDrain(maxMarksPerDrain: 3);
      var runs = 0;
      Future<void> run() async {
        runs++;
        if (runs == 1) drain.mark();
      }

      for (var i = 0; i < 6; i++) {
        drain.mark();
      }
      expect(await drain.drain(run), 3);
      expect(drain.pendingMarks, 4);
      expect(await drain.drain(run), 3);
      expect(drain.pendingMarks, 1);
      expect(await drain.drain(run), 1);
      expect(runs, 7);
      expect(drain.pending, isFalse);
      // 非法上限（0/负数）不能让排水死循环；按 1 处理。
      final guarded = RebuildDrain(maxMarksPerDrain: 0)..mark()..mark();
      expect(await guarded.drain(run), 1);
      expect(await guarded.drain(run), 1);
      expect(guarded.pending, isFalse);
    });

    test('drain：无 pending 零跑、多次 mark 按上限分块、drain 中新增再跑', () async {
      final drain = RebuildDrain();
      var runs = 0;
      Future<void> run() async {
        runs++;
        if (runs == 1) drain.mark();
      }

      expect(await drain.drain(run), 0);
      expect(runs, 0);
      drain.mark();
      drain.mark();
      expect(drain.pending, isTrue);
      expect(await drain.drain(run), 2); // 2 初始标记一块排完
      expect(drain.pendingMarks, 1); // 排水期间新增的 1 条留给下一块
      expect(await drain.drain(run), 1);
      expect(runs, 3);
      expect(drain.pending, isFalse);
      expect(await drain.drain(run), 0);
    });
  });

  group('真 controller 接线', () {
    late Directory tmp;
    late AppDatabase db;
    late ProviderContainer container;

    setUp(() {
      SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
      tmp = Directory.systemTemp.createTempSync('t4_budget_');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    });
    tearDown(() {
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('云档 10 张 3 败：budget try/finally 全释放，补扫照常救回', () async {
      final thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      for (var i = 0; i < 10; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          kind: 'video',
          thumbPath: thumb.path,
        ));
      }
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = _FailingClient(const {'p2', 'p5', 'p8'});
      c.debugRamp = (
        target: 2,
        start: 2,
        step: 2,
        interval: Duration.zero,
      );
      final failed = await c.start();
      expect(failed, isEmpty);
      expect(db.ocrMeta.donePhotoIds().length, 10);
      expect(c.state.done, 10);
      expect(c.uploadBudget.inFlight, 0);
      expect(c.uploadBudget.active, 0);
      expect(c.uploadBudget.waiting, 0);
      expect(c.nativeCompressGate.active, 0);
      expect(c.nativeCompressGate.sourceInFlight, 0);
    });

    test('压缩真路径（video thumb + 大宽高）：permit 释放、autoCorrectionAngle=false、2MiB 护栏', () async {
      final src = File('${tmp.path}/large.jpg')
        ..writeAsBytesSync(List<int>.filled(256 * 1024, 0x42));
      final thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(PhotoMeta(
        id: 'c1',
        path: src.path,
        sha256: 'c1',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
        width: 4000,
        height: 3000,
        orientation: 90,
      ));
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      final seen = <String, Object?>{};
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async {
        seen['minWidth'] = minWidth;
        seen['minHeight'] = minHeight;
        seen['inSampleSize'] = inSampleSize;
        seen['rotate'] = rotate;
        seen['autoCorrectionAngle'] = autoCorrectionAngle;
        return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      };
      final client = _AcceptingClient();
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      await c.start();
      expect(client.width, 1280);
      expect(client.height, 960);
      expect(seen['minWidth'], 960); // 90° 对调入参
      expect(seen['minHeight'], 1280);
      expect(seen['inSampleSize'], 2);
      expect(seen['rotate'], 90);
      expect(seen['autoCorrectionAngle'], isFalse);
      expect(c.nativeCompressGate.active, 0);
      expect(c.nativeCompressGate.sourceInFlight, 0);
      expect(c.uploadBudget.inFlight, 0);
      expect(db.ocrMeta.donePhotoIds(), {'c1'});

      // 压缩抛错也走同一 finally：permit 不漏账，下一轮仍可准入。
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async => throw StateError('模拟原生压缩 OOM');
      db.db.execute('DELETE FROM ocr_meta WHERE photo_id = ?', ['c1']);
      await c.start();
      expect(c.nativeCompressGate.active, 0);
      expect(c.nativeCompressGate.sourceInFlight, 0);
    });
  });
}

class _AcceptingClient extends EnrichClient {
  _AcceptingClient()
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  int? width;
  int? height;

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    this.width = width;
    this.height = height;
    return EnrichResult(
      tags: const [
        ['示例', 0.9]
      ],
      top: '示例',
      mainTag: 0,
      ocrText: '',
      nBlocks: 0,
      meanScore: 0,
      density: 0,
      ocrVec: null,
      visualVec: Float32List(1152),
      partial: const [],
      faces: const [],
    );
  }
}

class _FailingClient extends EnrichClient {
  _FailingClient(this._firstTryFailing)
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  final Set<String> _firstTryFailing;
  final Map<String, int> _calls = {};

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    final n = (_calls[photoId] ?? 0) + 1;
    _calls[photoId] = n;
    if (n == 1 && _firstTryFailing.contains(photoId)) {
      throw const SocketException('模拟瞬态失败');
    }
    return EnrichResult(
      tags: const [
        ['示例', 0.9]
      ],
      top: '示例',
      mainTag: 0,
      ocrText: '',
      nBlocks: 0,
      meanScore: 0,
      density: 0,
      ocrVec: null,
      visualVec: Float32List(1152),
      partial: const [],
      faces: const [],
    );
  }
}
