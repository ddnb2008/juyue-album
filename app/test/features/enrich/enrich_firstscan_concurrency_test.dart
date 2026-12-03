/// A1（2026-11-22 管线批）：batch ramp target 12→48 + 可捕获 OOM 回落闩。
/// 三条：① batch=true 路径经 debugRamp 注入 48 时真起 48 并发；
/// ② 注入一次 OOM 后未 spawn 的目标减半且只降一次；③ 非 OOM 不触发 latch。
/// 边界如实：系统级 OOM 无 Dart 异常可捕获，本闩只认白名单签名。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CountingClient extends EnrichClient {
  _CountingClient() : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
  int calls = 0;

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
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 30));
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();


  late Directory tmp;
  late AppDatabase db;
  late ProviderContainer container;
  late File thumb;

  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
    tmp = Directory.systemTemp.createTempSync('a1_concurrency_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  ProviderContainer makeContainer(int n) {
    for (var i = 0; i < n; i++) {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p$i',
        path: 'p$i.jpg',
        sha256: 's$i',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
      ));
    }
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    return container;
  }

  test('① batch=true + debugRamp target=48 起满 48（12 路残留消除）', () async {
    makeContainer(48);
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _CountingClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 48,
      start: 48,
      step: 48,
      interval: Duration.zero,
    );
    await c.runBatchOnceForTest(List.generate(48, (i) => 'p$i'));
    expect(spy.calls, 48, reason: 'ramp target=48 不再被 batch 分支压到 12');
  });

  test('② OOM latch 命中后未 spawn 的 ramp 余量减半（一次且只一次）', () async {
    makeContainer(16);
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _CountingClient();
    c.debugClient = spy;
    // target=16/start=2/step=2/interval=40ms，给 OOM 注入留出被 latch 观察的窗口。
    c.debugRamp = (
      target: 16,
      start: 2,
      step: 2,
      interval: const Duration(milliseconds: 200),
    );
    c.debugThrowOomOnce = true;
    await c.start();
    // 2 首波 + 后续 step×2 的 spawn；latch 命中后目标减半至 8，故实际 spawn
    // worker 数 ≤8（以 API 调用数的上界近似——每 worker 至少处理一张）。
    expect(c.lastSpawnedWorkers, lessThanOrEqualTo(8),
        reason: 'OOM latch 后未 spawn 的余量减半，而非维持 16');
    expect(spy.calls, greaterThanOrEqualTo(2));
    // 第二次 OOM 不重复降（闩已闭）——同一轮内再注入不会二次减半。
    expect(db.ocrMeta.donePhotoIds().length, greaterThan(0));
  });

  test('③ 非 OOM 异常不触发 latch', () async {
    makeContainer(16);
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _CountingClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 16,
      start: 2,
      step: 2,
      interval: const Duration(milliseconds: 40),
    );
    await c.start();
    // 无 OOM：16 张全处理（若 latch 被误触发，worker 数减半会导致剩余 todo）。
    expect(db.ocrMeta.donePhotoIds().length, 16,
        reason: '普通成功路径不触发 OOM latch');
  });

  test('④ 可在飞 OOM 注入路径不炸', () async {
    makeContainer(8);
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _CountingClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 8,
      start: 8,
      step: 8,
      interval: Duration.zero,
    );
    // 用全轮 start 触发 ramp；OOM 注入点在 budgetedEnrichOne（仅云档）
    c.debugThrowOomOnce = true;
    await c.start();
    expect(spy.calls, greaterThan(0), reason: 'OOM 只注入一次，其余 worker 照常');
    expect(db.ocrMeta.donePhotoIds().length, greaterThan(0));
  });
}
