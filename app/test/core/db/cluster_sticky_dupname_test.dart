/// cluster_dao 重名 user 簇 sticky 认领累积 + setName debug 断言
/// （MD-b3residual-a，B5 债务批 U4）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;
  late ClusterDao dao;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('cluster_sticky_dupname_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
    dao = db.clusterDao;
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  (ClusterRow, Float32List, List<(String, double)>) t22Cluster(
      String id, int size,
      [List<String> photoIds = const [], String? name]) {
    for (final p in photoIds) {
      db.db.execute(
          'INSERT OR IGNORE INTO photo_meta(id, path, sha256, modality, '
          'time_source, width, height, deleted, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [p, '/$p.jpg', 's-$p', 'photo', 'exif', 100, 100, 0, 0]);
    }
    return (
      ClusterRow(clusterId: id, name: name, size: size, named: 0),
      Float32List(1024),
      [for (final p in photoIds) (p, 0.5)],
    );
  }

  (String? name, int named, String? nameSrc) nameOfFull(String cid) {
    final r = db.db.select(
        'SELECT name, named, name_src FROM cluster WHERE cluster_id = ?',
        [cid]).first;
    return (r['name'] as String?, r['named'] as int, r['name_src'] as String?);
  }

  test('sticky: 两个同名 user 旧簇 → 高 retention 目标得名（非按插入序）', () {
    // 两个不同旧簇 user 命了同一个名（MD-b3residual-a 场景）：旧甲 100 张
    // 先插入，旧乙 100 张后插入。修复前 claimsByName 按名整条覆写，乙的
    // 认领集（retention 0.6）静默吞掉甲的认领集（retention 0.8），名字按
    // 遍历序落到低分目标；修复后累积进同一桶，严格最高 retention（0.8）
    // 赢——胜者由 retention 决定而非插入序。
    final oldA = [for (var i = 1; i <= 100; i++) 'p$i'];
    final oldB = [for (var i = 101; i <= 200; i++) 'p$i'];
    dao.replaceAll([
      t22Cluster('c0001', 100, oldA),
      t22Cluster('c0002', 100, oldB),
    ]);
    dao.setName('c0001', '海边', nameSrc: 'user');
    dao.setName('c0002', '海边', nameSrc: 'user');

    // 新簇 cX 含甲 80 张（retention 0.8），cY 含乙 60 张（retention 0.6）
    dao.replaceAll([
      t22Cluster('cX', 80, oldA.sublist(0, 80)),
      t22Cluster('cY', 60, oldB.sublist(0, 60)),
    ]);

    final (nameX, _, srcX) = nameOfFull('cX');
    final (nameY, _, srcY) = nameOfFull('cY');
    expect(nameX, '海边',
        reason: '同名认领累积后按严格最高 retention（0.8 > 0.6）裁决');
    expect(srcX, 'user');
    expect(nameY, isNull,
        reason: '低 retention 目标（0.6）不得靠后插入序抢到名字');
    expect(srcY, 'auto', reason: '未命名簇 name_src 恒 auto');
  });

  test('setName: 空/纯空白名抛运行时错误（#55 release 也生效）', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('c1', 1, X'00000000', 0, 0)");
    expect(
      () => dao.setName('c1', '', nameSrc: 'user'),
      throwsA(isA<ArgumentError>()),
      reason: '空簇名会污染 named=1 语义（有名却不可见）',
    );
    expect(
      () => dao.setName('c1', '   ', nameSrc: 'user'),
      throwsA(isA<ArgumentError>()),
      reason: '纯空白簇名等价于空名',
    );
    // 正例对照：合法名照常写入
    dao.setName('c1', '  正式名  ', nameSrc: 'user');
    final (name, named, src) = nameOfFull('c1');
    expect(name, '  正式名  ');
    expect(named, 1);
    expect(src, 'user');
  });

  test('setName: 非法 nameSrc 在 debug 下抛断言', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('c1', 1, X'00000000', 0, 0)");
    expect(
      () => dao.setName('c1', '合法名', nameSrc: 'bogus'),
      throwsA(isA<AssertionError>()),
      reason: 'name_src 只收 auto/user，非法值会污染 sticky 继承语义',
    );
    // 正例对照：auto 与 user 两个合法值均放行
    dao.setName('c1', '自动名', nameSrc: 'auto');
    expect(nameOfFull('c1').$3, 'auto');
    dao.setName('c1', '手动名', nameSrc: 'user');
    expect(nameOfFull('c1').$3, 'user');
  });
}
