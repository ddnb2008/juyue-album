/// K1（2026-11-26）：查重扫描按库内容进程内共享——同一份库只扫一次。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart';

import '../../helpers/db_kit.dart';

void main() {
  // scanDedup 走 compute（新 isolate）：binding 先行初始化。
  TestWidgetsFlutterBinding.ensureInitialized();

  PhotoMeta photo(String id, {int? phash, bool deleted = false}) =>
      testPhotoMeta(id).copyWith(phash: phash, deleted: deleted);

  Float32List vec(double b) {
    final v = Float32List(4);
    v[0] = 1;
    v[1] = b;
    return v;
  }

  test('同一份库扫两次：第二次直接返回上次的报告（同一个对象）', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    db.photoMeta.upsert(photo('p2', phash: 0));
    final r1 = await dedupScan(db);
    final r2 = await dedupScan(db);
    expect(identical(r1, r2), isTrue);
    expect(r1.dupGroups.single.members, ['p1', 'p2']);
  });

  test('库变了（多一张照片）：重新扫描，拿到新报告', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    final r1 = await dedupScan(db);
    expect(r1.dupGroups, isEmpty);
    db.photoMeta.upsert(photo('p2', phash: 0));
    final r2 = await dedupScan(db);
    expect(identical(r1, r2), isFalse);
    expect(r2.dupGroups.single.members, ['p1', 'p2']);
  });

  test('两个并发调用并入同一次扫描', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    final reports = await Future.wait([dedupScan(db), dedupScan(db)]);
    expect(identical(reports[0], reports[1]), isTrue);
  });

  test('扫描失败：在途 future 被清掉，下一次调用重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    var calls = 0;
    Future<DedupReport> flaky(AppDatabase _) async {
      calls++;
      if (calls == 1) throw StateError('boom');
      return const DedupReport(
          dupGroups: [DupGroup(members: ['p1'], keep: 'p1', lapVars: {'p1': 1})]);
    }

    await expectLater(dedupScan(db, scan: flaky), throwsStateError);
    expect(calls, 1);
    final r = await dedupScan(db, scan: flaky);
    expect(calls, 2, reason: '失败后不得并入已失败的在途 future');
    expect(r.dupGroups.single.members, ['p1']);
    // 成功报告入库：库没变，第三次调用不再扫描。
    await dedupScan(db, scan: flaky);
    expect(calls, 2);
  });

  test('软删照片的向量不进扫描：相似组不含已删照片，软删本身触发重扫', () async {
    final db = tempDb();
    for (final id in ['p6', 'p7', 'p8']) {
      db.photoMeta.upsert(photo(id));
    }
    db.visualVec.upsert('p6', vec(0));
    db.visualVec.upsert('p7', vec(0.1)); // 与 p6 cos≈0.995
    db.visualVec.upsert('p8', vec(0.2)); // 与 p6 cos≈0.98
    final live = await dedupScan(db);
    expect(live.simGroups.single.members, ['p6', 'p7', 'p8']);

    db.photoMeta.upsert(photo('p8', deleted: true));
    expect(db.visualVec.count(), 3, reason: '软删不删向量行（本测试的盲区前提）');
    final after = await dedupScan(db);
    expect(after.simGroups.single.members, ['p6', 'p7']);
  });

  test('取消在飞扫描：future 抛查重已停止，下次正常扫描能重跑', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    final future = dedupScan(db,
        debugDelay: const Duration(milliseconds: 500));
    cancelDedupScan();
    Object? caught;
    try {
      await future;
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<StateError>());
    expect(caught.toString(), contains('查重已停止'));
    final after = await dedupScan(db);
    expect(after.dupGroups, isEmpty);
  });

  test('无活跃 isolate 时 cancelDedupScan 零副作用', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    final report = await dedupScan(db);
    cancelDedupScan(); // 自然完成后 no-op
    cancelDedupScan(); // 无在飞时重复 no-op
    expect(identical(await dedupScan(db), report), isTrue);
  });

  test('自然完成与取消竞态不 double-complete', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    for (var i = 0; i < 5; i++) {
      final future = dedupScan(db,
          debugDelay: const Duration(milliseconds: 20));
      cancelDedupScan();
      Object? caught;
      try {
        await future;
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<StateError>());
    }
    final clean = await dedupScan(db);
    expect(clean.dupGroups, isEmpty, reason: '反复取消后仍能正常扫描');
  });

  test('扫描异常统一以 StateError 抛出（不含原文），失败后可重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    // 注入一个会抛的 scan 验证 StateError 出口契约（非 isolate 内但同异常类型）。
    Future<DedupReport> boom(AppDatabase _) async => throw ArgumentError('synthetic');
    await expectLater(dedupScan(db, scan: boom), throwsStateError);
    final ok = await dedupScan(db);
    expect(ok.dupGroups, isEmpty, reason: '失败后下一次调用可重扫');
  });

  // P3：缓存键加 pHash / dHash 分量——同 id 重算哈希后不再返回过期报告。
  test('照片数与最大 id 不变、仅 pHash 改变：重新扫描', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', phash: 0));
    var scans = 0;
    Future<DedupReport> counting(AppDatabase _) async {
      scans++;
      return const DedupReport();
    }

    await dedupScan(db, scan: counting);
    expect(scans, 1);
    db.photoMeta.upsert(photo('p1', phash: 1)); // 同 id、新 pHash：行数与最大 id 都没变
    await dedupScan(db, scan: counting);
    expect(scans, 2, reason: '仅 pHash 变化也必须重扫');
    await dedupScan(db, scan: counting);
    expect(scans, 2, reason: '键未变时照旧复用上次报告');
  });

  test('仅 dHash 改变：重新扫描', () async {
    final db = tempDb();
    db.photoMeta.upsert(testPhotoMeta('p1').copyWith(phash: 0, dhash: 5));
    var scans = 0;
    Future<DedupReport> counting(AppDatabase _) async {
      scans++;
      return const DedupReport();
    }

    await dedupScan(db, scan: counting);
    expect(scans, 1);
    db.photoMeta.upsert(testPhotoMeta('p1').copyWith(phash: 0, dhash: 6));
    await dedupScan(db, scan: counting);
    expect(scans, 2, reason: '仅 dHash 变化也必须重扫');
  });
}
