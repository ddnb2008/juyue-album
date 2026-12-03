/// movePhotoToNewSingleton 事务测试（T3，2026-11-04）。
///
/// 验证：事务保护（BEGIN + INSERT + reassignPhotoTx + COMMIT）、
/// photo_cluster 行数恒定、新单张簇创建、源簇 size 减少。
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
    tmpDir = Directory.systemTemp.createTempSync('cluster_move_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  group('movePhotoToNewSingleton 服务层', () {
    test('黄金路径：移出后 photo_cluster 行数恒定、新簇创建、源簇 size 减少', () {
      // 准备：3 张照片 + 1 个簇（size=3）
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

      final beforePcCount = db.db
          .select('SELECT COUNT(*) c FROM photo_cluster')
          .first['c'] as int;
      final beforeClusterCount =
          db.db.select('SELECT COUNT(*) c FROM cluster').first['c'] as int;

      // 执行移出 p1
      final oldCid = movePhotoToNewSingleton(photoId: 'p1', db: db);
      expect(oldCid, equals('c001'));

      // 验证：photo_cluster 行数恒定
      final afterPcCount = db.db
          .select('SELECT COUNT(*) c FROM photo_cluster')
          .first['c'] as int;
      expect(afterPcCount, equals(beforePcCount));

      // 验证：新簇创建（总数 +1）
      final afterClusterCount =
          db.db.select('SELECT COUNT(*) c FROM cluster').first['c'] as int;
      expect(afterClusterCount, equals(beforeClusterCount + 1));

      // 验证：源簇 size 从 3 变为 2
      final sourceCluster = db.clusterDao.listAll().firstWhere((c) => c.clusterId == 'c001');
      expect(sourceCluster.size, equals(2));

      // 验证：p1 已挂到新单张簇
      final newCid = db.clusterDao.clusterOf('p1');
      expect(newCid, isNotNull);
      expect(newCid!.startsWith('move_'), isTrue);

      final newCluster = db.clusterDao.listAll().firstWhere((c) => c.clusterId == newCid);
      expect(newCluster.size, equals(1));

      // 验证：p2、p3 仍在源簇
      expect(db.clusterDao.clusterOf('p2'), equals('c001'));
      expect(db.clusterDao.clusterOf('p3'), equals('c001'));
    });

    test('含无向量成员：移出 rep 不抛且新代表在有向量成员中改指（#90）', () {
      // 3 成员簇，p2 无向量（enrich 中断态）；rep=p1。移出 rep 后源簇
      // 剩余成员含无向量者——修复前把全成员列表与短向量表错位传给
      // pickRep，按位索引 RangeError 崩溃。
      for (final pid in ['p1', 'p3']) {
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
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 's-p2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      )); // p2 刻意不给任何向量

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 3, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2), ('p3', 0.3)],
        ),
      ], reps: {'c001': 'p1'});

      // 修复前此处 RangeError
      final oldCid = movePhotoToNewSingleton(photoId: 'p1', db: db);
      expect(oldCid, equals('c001'));

      // 新代表必须落在有向量成员中（p2 无向量不可当代表；p1 已移出）
      final rep = db.db
          .select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c001'")
          .first['rep_photo_id'] as String?;
      expect(rep, equals('p3'));
      // 源簇 size=2，p2/p3 仍在
      final sourceCluster =
          db.clusterDao.listAll().firstWhere((c) => c.clusterId == 'c001');
      expect(sourceCluster.size, equals(2));
      expect(db.clusterDao.clusterOf('p2'), equals('c001'));
      expect(db.clusterDao.clusterOf('p3'), equals('c001'));
    });

    test('移出已是单张簇的照片返回 null', () {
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

      final oldCid = movePhotoToNewSingleton(photoId: 'p1', db: db);
      expect(oldCid, isNull);
    });

    test('移出无簇照片返回 null', () {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.visualVec.upsert('p1', Float32List(1152));

      final oldCid = movePhotoToNewSingleton(photoId: 'p1', db: db);
      expect(oldCid, isNull);
    });

    test('软删成员不进质心/代表重算（#208 活成员口径）', () {
      // 3 成员簇，p2 软删（回收站）。移出 rep p1 后源簇质心必须只由
      // 活成员 p3 决定——修复前 memberIds 全行口径会把 p2 的向量混进
      // 质心，代表也可能落到软删照片上。
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 's-p1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p3',
        path: '/p3.jpg',
        sha256: 's-p3',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 's-p2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        deleted: true, // 回收站软删
      ));

      final v1 = Float32List(1152)..[0] = 1.0;
      final v2 = Float32List(1152)..[1] = 1.0;
      final v3 = Float32List(1152)..[2] = 1.0;
      db.visualVec.upsert('p1', v1);
      db.visualVec.upsert('p2', v2); // 软删但有向量（污染源）
      db.visualVec.upsert('p3', v3);

      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 2, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2), ('p3', 0.3)],
        ),
      ], reps: {'c001': 'p1'});

      final oldCid = movePhotoToNewSingleton(photoId: 'p1', db: db);
      expect(oldCid, equals('c001'));

      // 质心=活成员 p3 的单位向量；若 p2 混入则是 (e2+e3)/2（第 1、2 位各 0.5）。
      final blob = db.db
          .select("SELECT centroid FROM cluster WHERE cluster_id = 'c001'")
          .first['centroid'] as Uint8List;
      final floats = Float32List.view(
          blob.buffer, blob.offsetInBytes, blob.lengthInBytes ~/ 4);
      expect(floats[2], closeTo(1.0, 1e-6));
      expect(floats[1], closeTo(0.0, 1e-6));
      // 代表也不落软删照片。
      final rep = db.db
          .select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c001'")
          .first['rep_photo_id'] as String?;
      expect(rep, equals('p3'));
    });

    test('recomputeCentroid 活成员口径：软删成员向量不进质心（#208）', () {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/p1.jpg',
        sha256: 's-p1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/p2.jpg',
        sha256: 's-p2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16),
        deleted: true,
      ));
      final v1 = Float32List(1152)..[0] = 1.0;
      final v2 = Float32List(1152)..[1] = 1.0;
      db.visualVec.upsert('p1', v1);
      db.visualVec.upsert('p2', v2);
      db.clusterDao.replaceAll([
        (
          ClusterRow(clusterId: 'c001', size: 1, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2)],
        ),
      ]);

      recomputeCentroid(db: db, cid: 'c001');

      final blob = db.db
          .select("SELECT centroid FROM cluster WHERE cluster_id = 'c001'")
          .first['centroid'] as Uint8List;
      final floats = Float32List.view(
          blob.buffer, blob.offsetInBytes, blob.lengthInBytes ~/ 4);
      expect(floats[0], closeTo(1.0, 1e-6));
      expect(floats[1], closeTo(0.0, 1e-6));
    });

    test('T4：移出新簇复制源簇 embed_fp（非空源指纹逐字透传）', () {
      const sourceFp = '${AppConfig.embeddingModel}|c|1152';
      for (final pid in ['p1', 'p2']) {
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
          ClusterRow(clusterId: 'c001', size: 2, named: 0, embedFp: sourceFp),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2)],
        ),
      ]);

      expect(db.clusterDao.loadFingerprints()['c001'], sourceFp);
      expect(movePhotoToNewSingleton(photoId: 'p1', db: db), 'c001');
      final newCid = db.clusterDao.clusterOf('p1')!;
      final stored = db.db
          .select('SELECT embed_fp FROM cluster WHERE cluster_id = ?', [newCid])
          .first['embed_fp'] as String;
      expect(stored, sourceFp);
    });

    test('T4：源簇 fp 空串且成员有向量时按模型常量现算，不抛且非空', () {
      for (final pid in ['p1', 'p2']) {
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
          ClusterRow(clusterId: 'c001', size: 2, named: 0),
          Float32List(1152),
          const [('p1', 0.1), ('p2', 0.2)],
        ),
      ]);

      expect(movePhotoToNewSingleton(photoId: 'p1', db: db), 'c001');
      final newCid = db.clusterDao.clusterOf('p1')!;
      final stored = db.db
          .select('SELECT embed_fp FROM cluster WHERE cluster_id = ?', [newCid])
          .first['embed_fp'] as String;
      expect(stored, '${AppConfig.embeddingModel}|c|1152');
    });
  });
}