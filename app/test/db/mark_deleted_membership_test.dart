import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mark_del_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    for (final id in ['p1', 'p2']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.db.execute(
        "INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c1', NULL, 2, X'', 0, 0)");
    db.db.execute(
        "INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('p1','c1',0.1)");
    db.db.execute(
        "INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('p2','c1',0.2)");
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('markDeleted 返回受影响行数 + 簇 size 同事务回填（A9）', () {
    expect(db.photoMeta.markDeleted(['p1']), 1);
    expect(
        db.clusterDao.listAll().firstWhere((c) => c.clusterId == 'c1').size,
        1); // 修复前 size 虚高停在 2
  });

  test('markDeleted 幂等计数：重复软删返 0（T7）', () {
    expect(db.photoMeta.markDeleted(['p1']), 1);
    expect(db.photoMeta.markDeleted(['p1']), 0);
  });

  test('loadMembership 读侧过滤：软删不出成员表，恢复后回来（A9）', () {
    expect(db.clusterDao.loadMembership().containsKey('p1'), isTrue);
    db.photoMeta.markDeleted(['p1']);
    expect(db.clusterDao.loadMembership().containsKey('p1'), isFalse);
    expect(db.clusterDao.loadMembership().containsKey('p2'), isTrue);
    expect(db.photoMeta.restore(['p1']), 1);
    expect(db.clusterDao.loadMembership().containsKey('p1'),
        isTrue); // 撤销回簇（photo_cluster 行保留）
    expect(
        db.clusterDao.listAll().firstWhere((c) => c.clusterId == 'c1').size,
        2); // size 双向回填
  });

  test('restore 从未软删的行返 0（不加 deleted=1 前件时全匹配都会当成功）', () {
    expect(db.photoMeta.restore(['p1']), 0);
  });
}
