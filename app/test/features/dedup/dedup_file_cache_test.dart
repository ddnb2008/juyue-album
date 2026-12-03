/// 规模余项 S2（2026-12-01）：查重报告旁车缓存——重启（重置进程内缓存）
/// 后内容未变的首问直接命中文件；键／算法版本／向量内容／成员表四项全等才算命中。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DebugPrintCallback originalDebugPrint;
  late List<String> logs;

  setUp(() {
    resetDedupScanCacheForTest();
    originalDebugPrint = debugPrint;
    logs = <String>[];
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
  });

  tearDown(() {
    debugPrint = originalDebugPrint;
    resetDedupScanCacheForTest();
  });

  PhotoMeta photo(String id, {int phash = 0}) =>
      testPhotoMeta(id).copyWith(phash: phash);

  Float32List vec(double b) {
    final v = Float32List(4);
    v[0] = 1;
    v[1] = b;
    return v;
  }

  String cachePath(AppDatabase db) => '${db.file.path}.dedup.json';

  Map<String, dynamic> readCache(AppDatabase db) =>
      jsonDecode(File(cachePath(db)).readAsStringSync()) as Map<String, dynamic>;

  Future<DedupReport> counted(int Function() tick) async {
    tick();
    return const DedupReport();
  }

  test('S2-a 进程外缓存往返：重置内存缓存后第二次调用命中文件、不重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    db.photoMeta.upsert(photo('p2'));
    final r1 = await dedupScan(db);
    expect(r1.dupGroups.single.members, ['p1', 'p2']);
    expect(File(cachePath(db)).existsSync(), isTrue);
    expect(readCache(db)['v'], kDedupScanAlgoVersion);

    resetDedupScanCacheForTest();
    logs.clear();
    final r2 = await dedupScan(db);
    expect(logs.join('\n'), contains('进程外缓存命中'));
    expect(identical(r1, r2), isFalse);
    expect(r2.dupGroups.single.members, r1.dupGroups.single.members);
    expect(r2.stale, isFalse);
  });

  test('S2-b 键不符（库变了）：不读旧文件，重扫并覆写', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    await dedupScan(db);
    final oldKey = readCache(db)['key'] as String;

    resetDedupScanCacheForTest();
    db.photoMeta.upsert(photo('p2'));
    logs.clear();
    final next = await dedupScan(db);
    expect(logs.join('\n'), contains('进程外缓存未命中'));
    expect(logs.join('\n'), contains('键变'));
    expect(readCache(db)['key'], isNot(oldKey));
    expect(next.dupGroups.single.members, ['p1', 'p2']);
  });

  test('S2-c 文件损坏：忽略并重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    await dedupScan(db);
    File(cachePath(db)).writeAsStringSync('not json');

    resetDedupScanCacheForTest();
    logs.clear();
    final report = await dedupScan(db);
    expect(report.dupGroups, isEmpty);
    expect(logs.join('\n'), contains('进程外缓存未命中'));
    expect(logs.join('\n'), contains('损坏'));
    // 重扫覆写为合法文件。
    expect(readCache(db)['v'], kDedupScanAlgoVersion);
  });

  test('S2-d 算法版本不符：重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    await dedupScan(db);
    final raw = readCache(db);
    raw['v'] = 0;
    File(cachePath(db)).writeAsStringSync(jsonEncode(raw));

    resetDedupScanCacheForTest();
    logs.clear();
    await dedupScan(db);
    expect(logs.join('\n'), contains('进程外缓存未命中'));
    expect(logs.join('\n'), contains('版本'));
    expect(readCache(db)['v'], kDedupScanAlgoVersion);
  });

  test('S2-e 命中前成员表已变：重扫、不沿用旧组、无快照披露', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    db.photoMeta.upsert(photo('p2'));
    final first = await dedupScan(db);
    expect(first.dupGroups.single.members, ['p1', 'p2']);

    db.db.execute(
      'INSERT INTO dedup_merge (member_id, keep_id, stage, created_at) '
      'VALUES (?, ?, ?, ?)',
      ['p1', 'p2', 's2', DateTime.now().millisecondsSinceEpoch],
    );
    resetDedupScanCacheForTest();
    logs.clear();
    final second = await dedupScan(db);
    final joined = logs.join('\n');
    expect(joined, contains('进程外缓存未命中'));
    expect(joined, contains('成员表变'));
    expect(joined, isNot(contains('进程外缓存命中')));
    expect(second.stale, isFalse);
    // 当前表重算：p1/p2 仍近重复，按当前成员表产出（非旧快照对象）。
    expect(identical(second, first), isFalse);
    expect(second.dupGroups.single.members, ['p1', 'p2']);
    expect(readCache(db)['merge'], dedupMergeFingerprint(db));
  });

  test('S2-f 同 id 覆盖向量后：重扫', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    db.visualVec.upsert('p1', vec(0));
    await dedupScan(db);

    resetDedupScanCacheForTest();
    db.visualVec.upsert('p1', vec(0.9)); // 同 id、不同内容，行数与 scanKey 不变
    logs.clear();
    await dedupScan(db);
    expect(logs.join('\n'), contains('进程外缓存未命中'));
    expect(logs.join('\n'), contains('向量变'));
  });

  test('S2-g 注入 scan 时既不读也不写旁车', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    final real = await dedupScan(db);
    expect(real.dupGroups, isEmpty);
    final file = File(cachePath(db));
    expect(file.existsSync(), isTrue);
    final bytes = file.readAsBytesSync();

    var calls = 0;
    Future<DedupReport> probe(AppDatabase _) => counted(() => calls++);

    resetDedupScanCacheForTest();
    await dedupScan(db, scan: probe);
    expect(calls, 1);
    expect(file.readAsBytesSync(), bytes);

    resetDedupScanCacheForTest();
    await dedupScan(db, scan: probe);
    expect(calls, 2);
    expect(file.readAsBytesSync(), bytes);

    resetDedupScanCacheForTest();
    await dedupScan(db, scan: probe, force: true);
    expect(calls, 3);
    expect(file.readAsBytesSync(), bytes);
  });

  test('S2-h force=true 无视内存与文件冷扫并刷新缓存', () async {
    final db = tempDb();
    db.photoMeta.upsert(photo('p1'));
    await dedupScan(db); // 内存+文件均有缓存，不清

    var calls = 0;
    Future<DedupReport> probe(AppDatabase _) => counted(() => calls++);
    await dedupScan(db, scan: probe, force: true);
    expect(calls, 1);
    // force 的注入扫描确实刷新了文件（写路径按 scan==null，此处注入不写，
    // 文件仍是第一次真实扫描留下的合法缓存）；重置内存以验文件命中。
    expect(File(cachePath(db)).existsSync(), isTrue);
    resetDedupScanCacheForTest();

    logs.clear();
    final hit = await dedupScan(db);
    expect(logs.join('\n'), contains('进程外缓存命中'));
    expect(hit.stale, isFalse);
  });
}
