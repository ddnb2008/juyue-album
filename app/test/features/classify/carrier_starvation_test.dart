/// 载体判定主线程饿死回归测试（2026-11-10 真机 ANR 取证）。
///
/// 真机症状：input dispatch timed out 5001ms, 主线程 46.5s user CPU,
/// App 被杀。根因：classifyAll 的 for 循环在硬路由/目录缓存分支
/// 全程无 await，数百张图纯同步跑完，Timer.periodic 饿死。
///
/// 测试策略：200 张假图（全走硬路由/缓存分支，零真实 await），
/// 同时跑一个 Timer.periodic(Duration.zero) 计数器。
/// 有 yield → timer 能插空触发 → counter > 0。
/// 无 yield → 同步循环饿死 timer → counter == 0（RED 可证）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/so_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/carrier_service.dart';

class _FakeSo extends SoClient {
  @override
  Future<({String route, double conf})?> classifyDir(String dirName) async =>
      null;

  @override
  Future<({String carrier, double conf, double isDoc})?> classifyCarrier(
          String ocrText) async =>
      null;
}

PhotoMeta _meta(String id, {MediaSource src = MediaSource.saved, String? dir}) =>
    PhotoMeta(
      id: id,
      path: '/$id.jpg',
      sha256: 's-$id',
      modality: MediaModality.photo,
      textDominant: true,
      mediaSource: src,
      dirName: dir,
    );

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('carrier_starvation_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('classifyAll 不饿死事件循环（200 张硬路由/缓存分支）', () async {
    // 200 张图：100 张硬路由（scan/screenshot）+ 100 张目录缓存命中
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(_meta('h$i', src: MediaSource.scan));
    }
    db.photoMeta.saveDirRoute(
        dirName: 'CamScanner', route: 'doc', conf: 0.95, src: 'so_v1');
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(_meta('d$i', dir: 'CamScanner'));
    }

    // 事件循环探针：Timer.periodic(Duration.zero) 计数器
    var timerFires = 0;
    final timer = Timer.periodic(Duration.zero, (_) => timerFires++);

    try {
      final n = await CarrierService(_FakeSo()).classifyAll(db);

      // 分类结果正确性：200 张全判完（100 hard_doc + 100 dir_so）
      expect(n, 200);

      // 饿死探针：timer 必须触发过（yield 让出事件循环才办得到）
      // 无 yield → 同步循环饿死 timer → timerFires == 0 → RED
      expect(timerFires, greaterThan(0),
          reason: 'Timer.periodic 饿死=主线程无让出=ANR 前兆');
    } finally {
      timer.cancel();
    }
  });
}
