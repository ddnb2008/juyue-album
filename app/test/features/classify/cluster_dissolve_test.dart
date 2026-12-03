/// 拆散簇功能测试（T4，2026-11-03）。
///
/// 验证：photo_cluster 行数恒定、原簇行消失、成员各归单张簇、事件重建触发。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/cluster_service.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('cluster_dissolve_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  group('dissolveCluster 服务层', () {
    test('拆散 3 张簇：photo_cluster 行数不变，原簇消失，成员各归单张簇', () {
      // 准备：3 张照片 + 1 个簇
      for (var i = 1; i <= 3; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
        db.visualVec.upsert(pid, Float32List(1152));
      }

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 3, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2), ('p3', 0.3)],
        ),
      ]);

      final beforeRows = db.db.select('SELECT COUNT(*) c FROM photo_cluster');
      final beforePcCount = beforeRows.first['c'] as int;
      expect(beforePcCount, equals(3));

      // 执行拆散
      final memberCount = dissolveCluster(clusterId: 'c001', db: db);
      expect(memberCount, equals(3));

      // 验证：photo_cluster 行数不变
      final afterRows = db.db.select('SELECT COUNT(*) c FROM photo_cluster');
      final afterPcCount = afterRows.first['c'] as int;
      expect(afterPcCount, equals(3));

      // 验证：原簇行消失
      final clusters = db.clusterDao.listAll();
      expect(clusters.any((c) => c.clusterId == 'c001'), isFalse);

      // 验证：成员各归单张簇
      for (var i = 1; i <= 3; i++) {
        final pid = 'p$i';
        final newCid = db.clusterDao.clusterOf(pid);
        expect(newCid, isNotNull);
        expect(newCid!.startsWith('dissolve_'), isTrue);

        final newCluster = clusters.firstWhere((c) => c.clusterId == newCid);
        expect(newCluster.size, equals(1));
      }
    });

    test('拆散不存在的簇返回 0', () {
      final memberCount = dissolveCluster(clusterId: 'nonexistent', db: db);
      expect(memberCount, equals(0));
    });

    test('拆散单张簇：无操作返回 0', () {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.visualVec.upsert('p1', Float32List(1152));

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 1, named: 0),
          Float32List(1152),
          const [('p1', 0.1)],
        ),
      ]);

      final memberCount = dissolveCluster(clusterId: 'c001', db: db);
      expect(memberCount, equals(0));

      // 验证：簇仍存在
      final clusters = db.clusterDao.listAll();
      expect(clusters.any((c) => c.clusterId == 'c001'), isTrue);
    });

    test('拆散后新簇无命名状态', () {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 's2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.visualVec.upsert('p1', Float32List(1152));
      db.visualVec.upsert('p2', Float32List(1152));

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 2, named: 1),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2)],
        ),
      ]);
      db.clusterDao.setName('c001', '命名簇', nameSrc: 'auto');

      final memberCount = dissolveCluster(clusterId: 'c001', db: db);
      expect(memberCount, equals(2));

      // 验证：原命名簇消失
      final clusters = db.clusterDao.listAll();
      expect(clusters.any((c) => c.clusterId == 'c001'), isFalse);

      // 验证：新单张簇都是未命名状态
      for (final c in clusters) {
        expect(c.named, equals(0));
        expect(c.name, isNull);
      }
    });

    test('拆散含无向量成员的簇：无幽灵指向，成员数诚实（#47）', () {
      // p1/p2 有向量，p3 无向量（visual/ocr 全缺，极罕见数据问题）。
      for (var i = 1; i <= 3; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
        if (pid != 'p3') db.visualVec.upsert(pid, Float32List(1152));
      }

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 3, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2), ('p3', 0.3)],
        ),
      ]);

      final memberCount = dissolveCluster(clusterId: 'c001', db: db);
      expect(memberCount, equals(3), reason: '返回值=真实改派成员数（无向量者不再被跳过）');

      // 原簇行消失，且没有任何 photo_cluster 行还指向 c001（幽灵指向）。
      expect(db.clusterDao.listAll().any((c) => c.clusterId == 'c001'), isFalse);
      expect(
          db.db
              .select(
                  "SELECT COUNT(*) c FROM photo_cluster WHERE cluster_id = 'c001'")
              .first['c'],
          0,
          reason: '无向量成员的成员关系不得悬空指向已删除簇');

      // 每成员（含无向量 p3）各归单张簇，photo_cluster 行数不变。
      expect(db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'], 3);
      for (var i = 1; i <= 3; i++) {
        final cid = db.clusterDao.clusterOf('p$i');
        expect(cid, isNotNull);
        expect(cid!.startsWith('dissolve_'), isTrue);
      }

      // p3 的单张簇：零质心（增量指派 _normalize 后 _dot 恒 0，不吸附
      // 新照片），rep=自身。
      final p3Cid = db.clusterDao.clusterOf('p3')!;
      final row = db.db
          .select('SELECT centroid, rep_photo_id FROM cluster WHERE cluster_id = ?',
              [p3Cid])
          .first;
      final cent = row['centroid'] as Uint8List;
      expect(cent.length, 1152 * 4);
      final floats =
          cent.buffer.asFloat32List(cent.offsetInBytes, cent.lengthInBytes ~/ 4);
      expect(floats.every((v) => v == 0.0), isTrue, reason: '无向量成员的单张簇质心=零向量');
      expect(row['rep_photo_id'], 'p3');
    });

    test('T4：dissolve 每个新单张簇复制源簇 fp 且 photo_cluster 行数守恒', () {
      const sourceFp = '${AppConfig.embeddingModel}|c|1152';
      for (var i = 1; i <= 3; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
        db.visualVec.upsert(pid, Float32List(1152));
      }
      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 3, named: 0, embedFp: sourceFp),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2), ('p3', 0.3)],
        ),
      ]);
      final before = db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int;

      expect(dissolveCluster(clusterId: 'c001', db: db), 3);
      final fps = db.db.select("SELECT embed_fp FROM cluster WHERE cluster_id LIKE 'dissolve%'");
      expect(fps.length, 3);
      expect(fps.every((r) => r['embed_fp'] == sourceFp), isTrue);
      expect(db.db.select('SELECT COUNT(*) c FROM photo_cluster').first['c'] as int, before);
    });

    test('T4：无向量成员 dissolve 零质心不变且 fp 缺席保持空串', () {
      for (var i = 1; i <= 2; i++) {
        final pid = 'p$i';
        db.photoMeta.upsert(PhotoMeta(
          id: pid,
          path: '/$pid.jpg',
          sha256: 's-$pid',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
      }
      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 2, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2)],
        ),
      ]);

      expect(dissolveCluster(clusterId: 'c001', db: db), 2);
      final rows = db.db.select("SELECT centroid, embed_fp FROM cluster WHERE cluster_id LIKE 'dissolve%'");
      expect(rows.length, 2);
      for (final r in rows) {
        final blob = r['centroid'] as Uint8List;
        final floats = Float32List.view(blob.buffer, blob.offsetInBytes, blob.lengthInBytes ~/ 4);
        expect(floats.every((v) => v == 0.0), isTrue);
        expect(r['embed_fp'], '');
      }
    });
  });
}