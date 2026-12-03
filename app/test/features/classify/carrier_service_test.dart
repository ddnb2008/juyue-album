/// 载体判定服务测试（plan Task 4 / spec §5 增量语义）：
/// 真 sqlite 临时库 + 假 SoClient（计数注入），不发真网络。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/llm/so_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/carrier_service.dart';

/// 假 SO 客户端：计数 + 可编程应答（null=fail-open）。
class _FakeSo extends SoClient {
  int dirCalls = 0;
  int carrierCalls = 0;
  ({String route, double conf})? dirAns;
  ({String carrier, double conf, double isDoc})? carrierAns;

  /// 指定目录名抛异常（#377：预热中途异常不丢已付费判定）。
  String? throwOnDir;

  @override
  Future<({String route, double conf})?> classifyDir(String dirName) async {
    dirCalls++;
    if (dirName == throwOnDir) throw StateError('so down');
    return dirAns;
  }

  @override
  Future<({String carrier, double conf, double isDoc})?> classifyCarrier(
      String ocrText) async {
    carrierCalls++;
    return carrierAns;
  }
}

/// 门控 SO：classifyCarrier 挂起直到测试放行（#200 双开守卫用）。
class _GateSo extends SoClient {
  final Completer<({String carrier, double conf, double isDoc})?> gate =
      Completer();
  int carrierCalls = 0;

  @override
  Future<({String carrier, double conf, double isDoc})?> classifyCarrier(
      String ocrText) async {
    carrierCalls++;
    return gate.future;
  }
}

/// 并行写手 SO：预热阶段把无目录行 p1 分类掉（#201 陈旧快照守卫用）。
class _WriterSo extends SoClient {
  AppDatabase? db;
  int dirCalls = 0;
  int carrierCalls = 0;

  @override
  Future<({String route, double conf})?> classifyDir(String dirName) async {
    dirCalls++;
    db?.photoMeta
        .updateCarrier('p1', carrier: 'doc', conf: 0.9, src: 'so_v1');
    return (route: 'scan', conf: 0.95);
  }

  @override
  Future<({String carrier, double conf, double isDoc})?> classifyCarrier(
      String ocrText) async {
    carrierCalls++;
    return (carrier: 'paper', conf: 0.8, isDoc: 0.3);
  }
}

PhotoMeta _meta(
  String id, {
  bool td = true,
  MediaSource src = MediaSource.saved,
  String? dir,
}) =>
    PhotoMeta(
      id: id,
      path: '/$id.jpg',
      sha256: 's-$id',
      modality: MediaModality.photo,
      textDominant: td,
      mediaSource: src,
      dirName: dir,
    );

void _ocr(AppDatabase db, String id, String text) => db.ocrMeta.upsert(OcrRow(
      photoId: id,
      text: text,
      density: 0.1,
      nBlocks: 9,
      status: 'done',
      source: 'mlkit',
    ));

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;
  late _FakeSo so;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('carrier_service_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
    so = _FakeSo();
  });

  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('routeHard 命中不调 SO（scan→doc/hard_scan，零 API）', () async {
    db.photoMeta.upsert(_meta('p1', src: MediaSource.scan));
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 1);
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'doc');
    expect(m.carrierSrc, 'hard_scan');
    expect(m.carrierConf, 1.0); // 物理硬路由不可推翻
    expect(so.dirCalls, 0);
    expect(so.carrierCalls, 0);
  });

  test('routeHard 命中 screenshot→screen/hard_screenshot', () async {
    db.photoMeta.upsert(_meta('p1', src: MediaSource.screenshot));
    await CarrierService(so).classifyAll(db);
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'screen');
    expect(m.carrierSrc, 'hard_screenshot');
  });

  test('carrier 已存在跳过（增量幂等，判定一次永不重算）', () async {
    db.photoMeta.upsert(_meta('p1'));
    db.photoMeta.updateCarrier('p1', carrier: 'doc', conf: 0.9, src: 'so_v1');
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 0);
    expect(so.carrierCalls, 0);
    // 判过一轮后再跑仍零调用。
    _ocr(db, 'p1', '试卷题目');
    expect(await CarrierService(so).classifyAll(db), 0);
    expect(so.carrierCalls, 0);
  });

  test('SO null 不落库（fail-open，下轮重试）', () async {
    db.photoMeta.upsert(_meta('p1'));
    _ocr(db, 'p1', '一份合同全文');
    so.carrierAns = null;
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 0);
    expect(db.photoMeta.findById('p1')!.carrier, isNull);
    expect(so.carrierCalls, 1); // 问过但无答案，不落库
  });

  test('dir_route 缓存命中不重查（零 SO 调用，dir_so 落库）', () async {
    db.photoMeta.saveDirRoute(
        dirName: 'CamScanner', route: 'doc', conf: 0.97, src: 'so_v1');
    db.photoMeta.upsert(_meta('p1', dir: 'CamScanner'));
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 1);
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'doc');
    expect(m.carrierSrc, 'dir_so');
    expect(m.carrierConf, 0.97);
    expect(so.dirCalls, 0);
    expect(so.carrierCalls, 0);
  });

  test('dir 缓存缺失→classifyDir 补缓存（pass 也落库防重查）', () async {
    so.dirAns = (route: 'camera', conf: 0.9); // camera→pass（映射仅两条）
    so.carrierAns = (carrier: 'paper', conf: 0.81, isDoc: 0.30);
    db.photoMeta.upsert(_meta('p1', dir: 'douyin'));
    _ocr(db, 'p1', '数学题 干支纪年法');
    await CarrierService(so).classifyAll(db);
    // pass 记录仍落库（route=''）。
    expect(db.photoMeta.loadDirRoutes()['douyin'], ('', 0.9, 'pass'));
    // pass 落第 1 层：douyin 极端例 paper/0.81/0.30→screen。
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'screen');
    expect(m.carrierSrc, 'so_v1');
    // 同目录第二张零 dir 查询（缓存生效）。
    db.photoMeta.upsert(_meta('p2', dir: 'douyin'));
    _ocr(db, 'p2', '又一道题');
    await CarrierService(so).classifyAll(db);
    expect(so.dirCalls, 1);
    expect(db.photoMeta.findById('p2')!.carrier, 'screen');
  });

  test('dir 高置信 scan→doc 生效（conf≥0.85，dir_so）', () async {
    so.dirAns = (route: 'scan', conf: 0.92);
    db.photoMeta.upsert(_meta('p1', dir: '扫描件'));
    _ocr(db, 'p1', '扫描文本');
    await CarrierService(so).classifyAll(db);
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'doc');
    expect(m.carrierSrc, 'dir_so');
    expect(so.carrierCalls, 0); // dir 已裁决，不落第 1 层
  });

  test('lowconf 也落库防重判（conf<0.35→lowconf/so_v1）', () async {
    so.carrierAns = (carrier: 'screen', conf: 0.2, isDoc: 0.9);
    db.photoMeta.upsert(_meta('p1'));
    _ocr(db, 'p1', '一张低置信截图');
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 1);
    final m = db.photoMeta.findById('p1')!;
    expect(m.carrier, 'lowconf');
    expect(m.carrierSrc, 'so_v1');
    // 第二轮不再重判（lowconf 已落库）。
    expect(await CarrierService(so).classifyAll(db), 0);
    expect(so.carrierCalls, 1);
  });

  test('非 td 图不判（text_dominant 是第 1 层准入门）', () async {
    db.photoMeta.upsert(_meta('p1', td: false));
    expect(await CarrierService(so).classifyAll(db), 0);
    expect(db.photoMeta.findById('p1')!.carrier, isNull);
    expect(so.carrierCalls, 0);
  });

  test('新判计数与分布（doc X / screen Y / visual Z / lowconf W）', () async {
    so.dirAns = (route: 'scan', conf: 0.95);
    so.carrierAns = (carrier: 'signage', conf: 0.7, isDoc: 0.1);
    db.photoMeta.upsert(_meta('a', src: MediaSource.scan)); // hard doc
    db.photoMeta.upsert(_meta('b', dir: 'CamScan')); // dir doc
    db.photoMeta.upsert(_meta('c')); // so visual
    db.photoMeta.upsert(_meta('d', src: MediaSource.screenshot)); // hard screen
    _ocr(db, 'c', '路牌文字');
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 4);
    expect(db.photoMeta.findById('a')!.carrier, 'doc');
    expect(db.photoMeta.findById('b')!.carrier, 'doc');
    expect(db.photoMeta.findById('c')!.carrier, 'visual');
    expect(db.photoMeta.findById('d')!.carrier, 'screen');
  });

  test('批量 flush：600 张硬路由全部落库（事务批量路径）', () async {
    // 600 张硬路由图（>500 触发批量 flush），验证批量路径生效。
    // 诚实标注（wave2 复审）：本测试锁终态正确性，不锁「走了批量路径」——
    // 现有 fakes 下逐行写与批量写终态逐位相同，RED 不可证（回退成逐行
    // _save 本测试仍绿）。批量路径本身由 DAO 层
    // updateCarrierBatch/saveDirRouteBatch 的事务测试锁（photo_meta_dao_test）。
    for (var i = 0; i < 600; i++) {
      db.photoMeta.upsert(_meta('h$i', src: MediaSource.scan));
    }
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 600);
    // 抽样验证：全部 600 张 carrier 三列都落库（事务批量路径）
    for (var i = 0; i < 600; i++) {
      final m = db.photoMeta.findById('h$i')!;
      expect(m.carrier, 'doc');
      expect(m.carrierConf, 1.0);
      expect(m.carrierSrc, 'hard_scan');
    }
  });

  test('批量 flush：硬路由+目录缓存+SO 三分支混合累积落库', () async {
    // 混合场景：硬路由 200 + 目录缓存 200 + SO 判定 200 = 600 张。
    // 同上诚实标注：锁三分支终态正确性；「批量 vs 逐行」不可在此分辨。
    so.dirAns = (route: 'scan', conf: 0.95);
    so.carrierAns = (carrier: 'paper', conf: 0.8, isDoc: 0.3);
    // 200 张硬路由
    for (var i = 0; i < 200; i++) {
      db.photoMeta.upsert(_meta('hard$i', src: MediaSource.scan));
    }
    // 200 张目录缓存
    db.photoMeta.saveDirRoute(
        dirName: 'CamScanner', route: 'doc', conf: 0.97, src: 'so_v1');
    for (var i = 0; i < 200; i++) {
      db.photoMeta.upsert(_meta('dir$i', dir: 'CamScanner'));
    }
    // 200 张 SO 判定
    for (var i = 0; i < 200; i++) {
      db.photoMeta.upsert(_meta('so$i'));
      _ocr(db, 'so$i', '文本内容$i');
    }
    final n = await CarrierService(so).classifyAll(db);
    expect(n, 600);
    // 验证三分支全部落库（批量路径）
    for (var i = 0; i < 200; i++) {
      expect(db.photoMeta.findById('hard$i')!.carrier, 'doc');
      expect(db.photoMeta.findById('dir$i')!.carrier, 'doc');
      expect(db.photoMeta.findById('so$i')!.carrier, 'screen'); // paper→screen
    }
  });

  test('dir 预热中途抛异常：已付费 dir 判定仍落库（#377 try/finally）', () async {
    so.dirAns = (route: 'scan', conf: 0.95);
    db.photoMeta.upsert(_meta('ok1', dir: 'A目录'));
    db.photoMeta.upsert(_meta('boom', dir: 'B目录'));
    so.throwOnDir = 'B目录'; // 异常发生在 B 目录（A 已判定未 flush）
    await expectLater(
        CarrierService(so).classifyAll(db), throwsStateError);
    // A 目录的已付费判定落库，下轮不重付。
    expect(db.photoMeta.loadDirRoutes()['A目录'], ('doc', 0.95, 'so_v1'));
  });

  test('双开守卫：首跑未结束时第二次 classifyAll 返回 0（#200）', () async {
    db.photoMeta.upsert(_meta('p1'));
    _ocr(db, 'p1', '一份合同全文');
    final gate = _GateSo();
    final svc = CarrierService(gate);
    final first = svc.classifyAll(db); // 挂起在 SO await
    await Future<void>.delayed(Duration.zero);
    expect(await svc.classifyAll(db), 0, reason: '双开被拒，返回 0 不重判');
    gate.gate.complete((carrier: 'paper', conf: 0.8, isDoc: 0.3));
    expect(await first, 1);
    expect(gate.carrierCalls, 1, reason: '只有首跑真正消耗 SO');
  });

  test('陈旧快照守卫：快照后被并行写手分类的行跳过 SO（#201）', () async {
    db.photoMeta.upsert(_meta('p1')); // 无目录，走 SO 层
    db.photoMeta.upsert(_meta('p2', dir: 'A目录')); // 有目录，触发预热
    _ocr(db, 'p1', '文本内容');
    final writer = _WriterSo()..db = db;
    final n = await CarrierService(writer).classifyAll(db);
    expect(writer.carrierCalls, 0,
        reason: 'p1 已被并行写手在预热期分类，付费调用前重读现值跳过');
    expect(n, 1); // 只有 p2 计入新判（dir_so）
    expect(db.photoMeta.findById('p1')!.carrier, 'doc');
    expect(db.photoMeta.findById('p2')!.carrier, 'doc');
    expect(db.photoMeta.findById('p2')!.carrierSrc, 'dir_so');
  });
}
