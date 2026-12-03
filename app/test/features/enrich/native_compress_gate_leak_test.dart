// T2（2026-11-09 压缩门泄漏）：acquire 曾在 try 之外、release 只在 finally——
// 若 acquire 自身或 acquire 与 try 之间的行抛错，permit 永久漏账 →
// _active 只涨不跌 → 全队列卡死 → 管线 running 不归。
// 本文件三重锁：①压缩抛错全量释放（finally 语义）②NativeCompressGate
// 双重 release 钳位安全（enrich_budget.dart release 的 <0 归零）
// ③结构锁——acquire 必须在 `var acquired = false;` 之后（即 try 之内）。
library;

import 'dart:io';
import 'dart:typed_data';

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

  late Directory tmp;
  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('t2_gate_leak_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  });
  tearDown(() {
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  group('T2 压缩门泄漏锁', () {
    test('压缩抛错：start() 完成不悬挂，gate 三计数全归零，下轮仍准入', () async {
      // 长边 4000 > 1280、文件 256KB < 64MB cap → 走压缩真路径。
      final src = File('${tmp.path}/large.jpg')
        ..writeAsBytesSync(List<int>.filled(256 * 1024, 0x42));
      final thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(PhotoMeta(
        id: 'g1',
        path: src.path,
        sha256: 'g1',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
        width: 4000,
        height: 3000,
      ));
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async => throw StateError('boom 测试注入');
      c.debugClient = _AcceptingClient();
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      // 泄漏的 permit 会让 Future.wait(workers) 永不返回——
      // timeout 让悬挂以失败呈报而非挂死测试。
      await c.start().timeout(const Duration(seconds: 30));
      expect(c.nativeCompressGate.active, 0);
      expect(c.nativeCompressGate.sourceInFlight, 0);
      expect(c.nativeCompressGate.waiting, 0);

      // 同一 controller 再跑一轮：gate 未卡死，压缩成功路径照常准入。
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      db.db.execute('DELETE FROM ocr_meta WHERE photo_id = ?', ['g1']);
      await c.start().timeout(const Duration(seconds: 30));
      expect(c.nativeCompressGate.active, 0);
      expect(c.nativeCompressGate.sourceInFlight, 0);
      expect(c.nativeCompressGate.waiting, 0);
      expect(db.ocrMeta.donePhotoIds(), {'g1'});
    });

    test('NativeCompressGate 双重 release 钳位归零不越负', () {
      // release 侧 <0 归零钳位（enrich_budget.dart）保证「acquire 抛错
      // 未得 permit、finally 误 release」不产生负账——本测试锁该钳位，
      // 它是 finally-acquired 守卫的最后一道保险。
      final gate = NativeCompressGate(permits: 2, sourceBudgetBytes: 1024);
      gate.acquire(512);
      expect(gate.active, 1);
      expect(gate.sourceInFlight, 512);
      gate.release(512);
      gate.release(512); // 未 acquire 过的二次释放
      expect(gate.active, 0);
      expect(gate.sourceInFlight, 0);
      expect(gate.waiting, 0);
      // 钳位后 gate 仍可正常准入。
      gate.acquire(256);
      expect(gate.active, 1);
      expect(gate.sourceInFlight, 256);
    });

    test('结构锁：acquire 在 acquired 标志声明之后（即 try 之内）', () {
      // 对 lib 源码的排序断言——这就是本修复本身。把 acquire 挪回
      // try 之外（修复回退）或删掉 acquired 守卫，本测试立即红。
      final source = File('lib/features/enrich/enrich_controller.dart')
          .readAsStringSync();
      final acquireIdx =
          source.indexOf('await nativeCompressGate.acquire(sourceBytes);');
      final acquiredIdx = source.indexOf('var acquired = false;');
      expect(acquireIdx, greaterThanOrEqualTo(0), reason: 'acquire 调用必须存在');
      expect(acquiredIdx, greaterThanOrEqualTo(0), reason: 'acquired 标志必须存在');
      expect(acquireIdx, greaterThan(acquiredIdx),
          reason: 'acquire 必须在 acquired 标志声明之后（try 之内）');
      expect(source.contains('if (acquired) nativeCompressGate.release(sourceBytes);'),
          isTrue,
          reason: 'finally 必须按 acquired 守卫 release');
    });
  });
}

class _AcceptingClient extends EnrichClient {
  _AcceptingClient()
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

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
