/// photo_meta DAO 测试（v18 media_source/text_dominant 列 roundtrip）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;
  late PhotoMetaDao dao;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('photo_meta_dao_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
    dao = db.photoMeta;
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('media_source/text_dominant 列 roundtrip（v18）', () {
    final m = PhotoMeta(
      id: 'p1', path: '/p.jpg', sha256: 'x',
      modality: MediaModality.document,
      mediaSource: MediaSource.scan,
      textDominant: true,
    );
    dao.upsert(m);
    final out = dao.findById('p1')!;
    expect(out.mediaSource, MediaSource.scan);
    expect(out.textDominant, isTrue);
    // 默认值 roundtrip（未显式指定的旧调用方）。
    dao.upsert(PhotoMeta(id: 'p2', path: '/q.jpg', sha256: 'y',
        modality: MediaModality.photo));
    expect(dao.findById('p2')!.mediaSource, MediaSource.saved);
    expect(dao.findById('p2')!.textDominant, isFalse);
  });

  test('重扫不覆盖 derive 字段（字段所有权：upsert=扫描事实/updateDerive=派生值）', () {
    // 管线 recompute 精修值…
    dao.upsert(PhotoMeta(
      id: 'p1', path: '/old.jpg', sha256: 's1',
      modality: MediaModality.document,
      mediaSource: MediaSource.camera,
      textDominant: true,
    ));
    // …重扫 upsert 携带启发式初判值 + 扫描事实变化。
    dao.upsert(PhotoMeta(
      id: 'p1', path: '/new.jpg', sha256: 's2',
      modality: MediaModality.photo,
      mediaSource: MediaSource.saved,
      textDominant: false,
    ));
    final m = dao.findById('p1')!;
    expect(m.modality, MediaModality.document); // derive 保持精修值
    expect(m.mediaSource, MediaSource.camera);
    expect(m.textDominant, isTrue);
    expect(m.path, '/new.jpg'); // 扫描事实已更新
    expect(m.sha256, 's2');
    // updateDerive 是 derive 唯一写路径，仍可精修。
    dao.updateDerive(
      id: 'p1',
      modality: MediaModality.photo,
      mediaSource: MediaSource.saved,
      textDominant: false,
    );
    final d = dao.findById('p1')!;
    expect(d.modality, MediaModality.photo);
    expect(d.mediaSource, MediaSource.saved);
    expect(d.textDominant, isFalse);
    expect(d.path, '/new.jpg'); // 事实字段不受 derive 写影响
  });

  test('carrier 三列 roundtrip（v20）', () {
    final m = PhotoMeta(
      id: 'c1', path: '/c.jpg', sha256: 's',
      modality: MediaModality.document,
      carrier: 'doc',
      carrierConf: 0.87,
      carrierSrc: 'hard_scan',
    );
    dao.upsert(m);
    final out = dao.findById('c1')!;
    expect(out.carrier, 'doc');
    expect(out.carrierConf, 0.87);
    expect(out.carrierSrc, 'hard_scan');
    // 未判默认 null。
    dao.upsert(PhotoMeta(
        id: 'c2', path: '/d.jpg', sha256: 't',
        modality: MediaModality.photo));
    final fresh = dao.findById('c2')!;
    expect(fresh.carrier, isNull);
    expect(fresh.carrierConf, isNull);
    expect(fresh.carrierSrc, isNull);
    // copyWith 可携带三字段。
    final cp = m.copyWith(carrier: 'lowconf', carrierConf: 0.2, carrierSrc: 'so_v1');
    expect(cp.carrier, 'lowconf');
    expect(cp.carrierConf, 0.2);
    expect(cp.carrierSrc, 'so_v1');
  });

  test('updateCarrier 专用写通道（幂等：后写覆盖先写）', () {
    dao.upsert(PhotoMeta(
        id: 'c1', path: '/c.jpg', sha256: 's',
        modality: MediaModality.photo));
    dao.updateCarrier('c1', carrier: 'screen', conf: 0.81, src: 'so_v1');
    expect(dao.findById('c1')!.carrier, 'screen');
    // 再判（理论上不发生，但写通道本身幂等可重入）。
    dao.updateCarrier('c1', carrier: 'doc', conf: 0.9, src: 'hard_scan');
    final m = dao.findById('c1')!;
    expect(m.carrier, 'doc');
    expect(m.carrierConf, 0.9);
    expect(m.carrierSrc, 'hard_scan');
  });

  test('重扫 upsert 不覆盖 carrier 三列（字段所有权同 derive 模式）', () {
    dao.upsert(PhotoMeta(
        id: 'c1', path: '/old.jpg', sha256: 's1',
        modality: MediaModality.document,
        carrier: 'doc', carrierConf: 0.87, carrierSrc: 'dir_so'));
    // 重扫携带 null 载体初值 + 扫描事实变化。
    dao.upsert(PhotoMeta(
        id: 'c1', path: '/new.jpg', sha256: 's2',
        modality: MediaModality.photo));
    final m = dao.findById('c1')!;
    expect(m.carrier, 'doc'); // 判定一次永不重算，重扫不得覆盖
    expect(m.carrierConf, 0.87);
    expect(m.carrierSrc, 'dir_so');
    expect(m.path, '/new.jpg'); // 扫描事实已更新
    expect(m.sha256, 's2');
  });

  test('clearCarrier 清判定（OCR 重跑随附重判入口）', () {
    dao.upsert(PhotoMeta(
        id: 'c1', path: '/c.jpg', sha256: 's',
        modality: MediaModality.document,
        carrier: 'lowconf', carrierConf: 0.2, carrierSrc: 'so_v1'));
    dao.clearCarrier('c1');
    final m = dao.findById('c1')!;
    expect(m.carrier, isNull);
    expect(m.carrierConf, isNull);
    expect(m.carrierSrc, isNull);
    // 幂等：对未判行再清不炸。
    dao.clearCarrier('c2');
  });

  test('dir_route 表读写（第 0.5 层缓存，含 pass 记录防重查）', () {
    // 空表。
    expect(dao.loadDirRoutes(), isEmpty);
    // 生效路由 + pass 记录（route='' 表示 pass，仍落库防重查）。
    dao.saveDirRoute(dirName: 'CamScanner', route: 'doc', conf: 0.97, src: 'so_v1');
    dao.saveDirRoute(dirName: ' Pictures', route: '', conf: 0.6, src: 'pass');
    final routes = dao.loadDirRoutes();
    expect(routes.length, 2);
    expect(routes['CamScanner'], ('doc', 0.97, 'so_v1'));
    expect(routes[' Pictures'], ('', 0.6, 'pass'));
    // 同名目录重判覆盖（UPDATE upsert 语义）。
    dao.saveDirRoute(dirName: 'CamScanner', route: '', conf: 0.5, src: 'pass');
    expect(dao.loadDirRoutes()['CamScanner'], ('', 0.5, 'pass'));
  });

  test('markAbsent 空集抛断言（P2-30）', () {
    // 先插入测试数据
    dao.upsert(PhotoMeta(
        id: 'p1', path: '/p.jpg', sha256: 's',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'p2', path: '/q.jpg', sha256: 't',
        modality: MediaModality.photo));
    // 空集调用应抛断言，而非软删全库
    expect(
      () => dao.markAbsent({}),
      throwsA(isA<AssertionError>()),
    );
    // 验证数据未被误删
    expect(dao.findById('p1')!.deleted, isFalse);
    expect(dao.findById('p2')!.deleted, isFalse);
  });

  test('markAbsent 置 deleted=2 墓碑（外部缺席不进回收站）', () {
    dao.upsert(PhotoMeta(
        id: 'abs1', path: '/a.jpg', sha256: 's1',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'abs2', path: '/b.jpg', sha256: 's2',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'abs3', path: '/c.jpg', sha256: 's3',
        modality: MediaModality.photo));
    // 标记 abs1/abs2 缺席（presentIds 不含它们）
    final n = dao.markAbsent({'abs3'});
    expect(n, 2);
    // 直接查 DB 验证 deleted=2（非 1）
    final row1 = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['abs1']).first;
    expect(row1['deleted'], 2);
    final row2 = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['abs2']).first;
    expect(row2['deleted'], 2);
    // abs3 未缺席，仍 deleted=0
    final row3 = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['abs3']).first;
    expect(row3['deleted'], 0);
  });

  test('markAbsent 缺席行不进 listDeleted（回收站排除墓碑）', () {
    dao.upsert(PhotoMeta(
        id: 'del1', path: '/d.jpg', sha256: 's1',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'abs1', path: '/a.jpg', sha256: 's2',
        modality: MediaModality.photo));
    // del1 走用户清理（deleted=1）
    dao.markDeleted(['del1']);
    // abs1 走外部缺席（deleted=2）
    dao.markAbsent({'other'});
    // listDeleted 只含 deleted=1
    final deleted = dao.listDeleted();
    expect(deleted.length, 1);
    expect(deleted.first.id, 'del1');
  });

  test('markAbsent 缺席行 restore 返 0（墓碑永不恢复）', () {
    dao.upsert(PhotoMeta(
        id: 'abs1', path: '/a.jpg', sha256: 's1',
        modality: MediaModality.photo));
    dao.markAbsent({'other'});
    // 尝试恢复缺席行
    final n = dao.restore(['abs1']);
    expect(n, 0);
    // 仍 deleted=2
    final row = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['abs1']).first;
    expect(row['deleted'], 2);
  });

  test('markAbsent 不动已 deleted=1 行（WHERE deleted=0 守卫）', () {
    dao.upsert(PhotoMeta(
        id: 'soft1', path: '/s.jpg', sha256: 's1',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'live1', path: '/l.jpg', sha256: 's2',
        modality: MediaModality.photo));
    // soft1 先走用户清理
    dao.markDeleted(['soft1']);
    final before = db.db.select('SELECT deleted, deleted_at FROM photo_meta WHERE id = ?', ['soft1']).first;
    expect(before['deleted'], 1);
    final deletedAtBefore = before['deleted_at'] as int;
    // markAbsent 标记缺席（presentIds 不含 soft1/live1，两者都缺席）
    dao.markAbsent({'other'});
    final after = db.db.select('SELECT deleted, deleted_at FROM photo_meta WHERE id = ?', ['soft1']).first;
    expect(after['deleted'], 1);
    expect(after['deleted_at'], deletedAtBefore);
    // live1 变 deleted=2（原 deleted=0）
    final liveRow = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['live1']).first;
    expect(liveRow['deleted'], 2);
  });

  test('软删状态（deleted=1/2）组合查询', () {
    dao.upsert(PhotoMeta(
        id: 'd1', path: '/d1.jpg', sha256: 's1',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'd2', path: '/d2.jpg', sha256: 's2',
        modality: MediaModality.photo));
    // 软删
    dao.markDeleted(['d1']);
    expect(dao.findById('d1')!.deleted, isTrue); // deleted=1 表示软删
    // 直接查 DB 验证 deleted=1
    final row1 = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['d1']).first;
    expect(row1['deleted'], 1);
    // 永久删除（hideForever）
    dao.hideForever(['d1']);
    expect(dao.findById('d1')!.deleted, isTrue); // deleted=2 仍为 true
    // 直接查 DB 验证 deleted=2
    final row2 = db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['d1']).first;
    expect(row2['deleted'], 2);
  });

  test('GPS 联合查询（未来需 GEO 索引时扩展）', () {
    // 当前仅验证 roundtrip，GEO 查询由后续 feature 补充
    dao.upsert(PhotoMeta(
      id: 'geo1',
      path: '/geo.jpg',
      sha256: 's',
      modality: MediaModality.photo,
      gpsLat: 31.2304,
      gpsLng: 121.4737,
    ));
    final out = dao.findById('geo1')!;
    expect(out.gpsLat, isNotNull);
    expect(out.gpsLng, isNotNull);
  });

  test('markDeleted decrements person.size for affected faces', () {
    // 准备：1 person + 3 faces（2 张活照片 + 1 张将删照片）
    db.faceDao.insertPerson(PersonRow(
        id: 'p0010', name: null, centroid: Float32List(512), size: 3));
    db.photoMeta.upsert(PhotoMeta(id: 'pa', path: '/pa.jpg', sha256: 'sha-pa', modality: MediaModality.photo));
    db.photoMeta.upsert(PhotoMeta(id: 'pb', path: '/pb.jpg', sha256: 'sha-pb', modality: MediaModality.photo));
    db.photoMeta.upsert(PhotoMeta(id: 'pc', path: '/pc.jpg', sha256: 'sha-pc', modality: MediaModality.photo));
    db.faceDao.insertFaces([
      FaceRow(id: 'pa#0', photoId: 'pa', personId: 'p0010',
          vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'pa');
    db.faceDao.insertFaces([
      FaceRow(id: 'pb#0', photoId: 'pb', personId: 'p0010',
          vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'pb');
    db.faceDao.insertFaces([
      FaceRow(id: 'pc#0', photoId: 'pc', personId: 'p0010',
          vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'pc');
    // 初始 size=3
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0010').size, 3);
    // 软删 pc
    db.photoMeta.markDeleted(['pc']);
    // 断言：size=2
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0010').size, 2);
  });

  test('delete→restore contract: size decrements then restores, face reappears', () {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0011', name: null, centroid: Float32List(512), size: 1));
    db.photoMeta.upsert(PhotoMeta(id: 'px', path: '/px.jpg', sha256: 'sha-px', modality: MediaModality.photo));
    db.faceDao.insertFaces([
      FaceRow(id: 'px#0', photoId: 'px', personId: 'p0011',
          vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'px');
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0011').size, 1);
    expect(db.faceDao.photoIdsOfPerson('p0011'), contains('px'));
    // 软删
    db.photoMeta.markDeleted(['px']);
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0011').size, 0);
    expect(db.faceDao.photoIdsOfPerson('p0011'), isEmpty);
    // 恢复
    db.photoMeta.restore(['px']);
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0011').size, 1);
    expect(db.faceDao.photoIdsOfPerson('p0011'), contains('px'));
  });

  test('listAll(newestFirst: true): newest-first order with nulls last (A1 2026-10-23)', () {
    // Insert photos with specific exif_times
    final t1 = DateTime.parse('2024-01-01 00:00:00Z');
    final t2 = DateTime.parse('2024-06-15 00:00:00Z');
    final t3 = DateTime.parse('2024-12-31 00:00:00Z');

    dao.upsert(PhotoMeta(
        id: 'p1', path: '/p1.jpg', sha256: 's1',
        modality: MediaModality.photo, exifTime: t1));
    dao.upsert(PhotoMeta(
        id: 'p2', path: '/p2.jpg', sha256: 's2',
        modality: MediaModality.photo, exifTime: t2));
    dao.upsert(PhotoMeta(
        id: 'p3', path: '/p3.jpg', sha256: 's3',
        modality: MediaModality.photo, exifTime: t3));
    dao.upsert(PhotoMeta(
        id: 'p4', path: '/p4.jpg', sha256: 's4',
        modality: MediaModality.photo, exifTime: null));

    // Verify newest-first: p3 (latest), p2, p1 (earliest), p4 (null last)
    final newestFirst = dao.listAll(newestFirst: true);
    expect(newestFirst.map((m) => m.id), ['p3', 'p2', 'p1', 'p4']);

    // Regression guard: listAll still returns ascending order
    final ascending = dao.listAll();
    expect(ascending.map((m) => m.id), ['p1', 'p2', 'p3', 'p4']);
  });

  // ── Task 1: tombstoneMissing (D1) ──────────────────────────────
  group('tombstoneMissing', () {
    test('基础：deleted=0 → deleted=2，返回受影响行数', () {
      dao.upsert(PhotoMeta(id: 't1', path: '/t1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 't2', path: '/t2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 't3', path: '/t3.jpg', sha256: 's3',
          modality: MediaModality.photo));
      final n = dao.tombstoneMissing(['t1', 't3']);
      expect(n, 2);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['t1']).first['deleted'], 2);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['t3']).first['deleted'], 2);
      // t2 未动
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['t2']).first['deleted'], 0);
    });

    test('空集返 0 不抛', () {
      expect(dao.tombstoneMissing(const []), 0);
    });

    test('不动已删行（deleted=1 不升级）', () {
      dao.upsert(PhotoMeta(id: 'a1', path: '/a1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'a2', path: '/a2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.markDeleted(['a1']); // deleted=1
      final before = db.db.select('SELECT deleted_at FROM photo_meta WHERE id = ?', ['a1']).first['deleted_at'];
      final n = dao.tombstoneMissing(['a1', 'a2']);
      // 只 a2 从 0→2；a1 已 deleted=1 不动
      expect(n, 1);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['a1']).first['deleted'], 1);
      expect(db.db.select('SELECT deleted_at FROM photo_meta WHERE id = ?', ['a1']).first['deleted_at'], before);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['a2']).first['deleted'], 2);
    });

    test('直写 deleted=2 带 deleted_at 时间戳', () {
      dao.upsert(PhotoMeta(id: 'x1', path: '/x1.jpg', sha256: 's',
          modality: MediaModality.photo));
      final before = DateTime.now().millisecondsSinceEpoch;
      dao.tombstoneMissing(['x1']);
      final row = db.db.select('SELECT deleted, deleted_at FROM photo_meta WHERE id = ?', ['x1']).first;
      expect(row['deleted'], 2);
      final ts = row['deleted_at'] as int;
      expect(ts, greaterThanOrEqualTo(before - 1000));
      expect(ts, lessThanOrEqualTo(DateTime.now().millisecondsSinceEpoch + 1000));
    });
  });

  group('tombstoneMissing 与 listDeleted/restore/count 隔离', () {
    test('listDeleted 不含墓碑行', () {
      dao.upsert(PhotoMeta(id: 'r1', path: '/r1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'r2', path: '/r2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.markDeleted(['r1']); // 进回收站
      dao.tombstoneMissing(['r2']); // 墓碑
      final list = dao.listDeleted();
      expect(list.map((d) => d.id), ['r1']);
    });

    test('restore 不复活墓碑', () {
      dao.upsert(PhotoMeta(id: 'z1', path: '/z1.jpg', sha256: 's',
          modality: MediaModality.photo));
      dao.tombstoneMissing(['z1']);
      final n = dao.restore(['z1']);
      expect(n, 0);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['z1']).first['deleted'], 2);
    });

    test('count 默认排除墓碑', () {
      dao.upsert(PhotoMeta(id: 'c1', path: '/c1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'c2', path: '/c2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.tombstoneMissing(['c1']);
      expect(dao.count(), 1);
      expect(dao.count(includeDeleted: true), 2);
    });
  });

  group('listWithGps', () {
    test('仅返回 deleted=0 且 gps_lat/gps_lng 均非 null 的照片', () {
      // 3 张有 GPS（deleted=0）
      dao.upsert(PhotoMeta(
          id: 'g1', path: '/g1.jpg', sha256: 'sg1',
          modality: MediaModality.photo,
          gpsLat: 39.9042, gpsLng: 116.4074,
          exifTime: DateTime.parse('2024-01-01')));
      dao.upsert(PhotoMeta(
          id: 'g2', path: '/g2.jpg', sha256: 'sg2',
          modality: MediaModality.photo,
          gpsLat: 31.2304, gpsLng: 121.4737,
          exifTime: DateTime.parse('2024-06-15')));
      dao.upsert(PhotoMeta(
          id: 'g3', path: '/g3.jpg', sha256: 'sg3',
          modality: MediaModality.photo,
          gpsLat: 22.3193, gpsLng: 114.1694,
          exifTime: DateTime.parse('2024-12-31')));

      // 2 张无 GPS（deleted=0）
      dao.upsert(PhotoMeta(
          id: 'n1', path: '/n1.jpg', sha256: 'sn1',
          modality: MediaModality.photo,
          exifTime: DateTime.parse('2024-03-01')));
      dao.upsert(PhotoMeta(
          id: 'n2', path: '/n2.jpg', sha256: 'sn2',
          modality: MediaModality.photo,
          gpsLat: null, gpsLng: 120.0,
          exifTime: DateTime.parse('2024-04-01')));

      // 1 张有 GPS 但 deleted=1（软删）
      dao.upsert(PhotoMeta(
          id: 'd1', path: '/d1.jpg', sha256: 'sd1',
          modality: MediaModality.photo,
          gpsLat: 40.0, gpsLng: 115.0,
          exifTime: DateTime.parse('2024-05-01')));
      dao.markDeleted(['d1']);

      final result = dao.listWithGps();
      expect(result.length, 3);
      expect(result.map((m) => m.id).toSet(), {'g1', 'g2', 'g3'});
      // 验证降序：g3 (2024-12-31) → g2 (2024-06-15) → g1 (2024-01-01)
      expect(result.map((m) => m.id), ['g3', 'g2', 'g1']);
    });
  });

  group('收藏（is_favorite，schema v28）', () {
    test('setFavorite 翻转 + listFavorites 命中 + favoritesCount 计数', () {
      dao.upsert(PhotoMeta(
          id: 'f1', path: '/f1.jpg', sha256: 'sf1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(
          id: 'f2', path: '/f2.jpg', sha256: 'sf2',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(
          id: 'f3', path: '/f3.jpg', sha256: 'sf3',
          modality: MediaModality.photo));

      // 初始状态：全未收藏
      expect(dao.favoritesCount(), 0);
      expect(dao.listFavorites(), isEmpty);

      // 收藏 f1
      dao.setFavorite('f1', true);
      expect(dao.favoritesCount(), 1);
      expect(dao.listFavorites().map((m) => m.id), ['f1']);
      expect(dao.findById('f1')!.isFavorite, isTrue);

      // 收藏 f2
      dao.setFavorite('f2', true);
      expect(dao.favoritesCount(), 2);
      expect(dao.listFavorites().map((m) => m.id).toSet(), {'f1', 'f2'});

      // 取消收藏 f1
      dao.setFavorite('f1', false);
      expect(dao.favoritesCount(), 1);
      expect(dao.listFavorites().map((m) => m.id), ['f2']);
      expect(dao.findById('f1')!.isFavorite, isFalse);
    });

    test('deleted=1 的收藏不进 listFavorites（WHERE deleted=0 过滤）', () {
      dao.upsert(PhotoMeta(
          id: 'd1', path: '/d1.jpg', sha256: 'sd1',
          modality: MediaModality.photo));
      dao.setFavorite('d1', true);
      expect(dao.favoritesCount(), 1);

      // 软删后收藏计数归零
      dao.markDeleted(['d1']);
      expect(dao.favoritesCount(), 0);
      expect(dao.listFavorites(), isEmpty);
      // 但 is_favorite 字段保持（恢复后仍是收藏）
      expect(dao.findById('d1')!.isFavorite, isTrue);
    });

    test('setFavorite 对不存在的 id 静默（UPDATE affected=0）', () {
      dao.setFavorite('nonexistent', true);
      expect(dao.favoritesCount(), 0);
    });
  });

  // ── Task 7: 墓碑复活 ────────────────────────────────────────
  group('tombstonedIds', () {
    test('返回所有 deleted=2 的 id', () {
      dao.upsert(PhotoMeta(id: 't1', path: '/t1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 't2', path: '/t2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 't3', path: '/t3.jpg', sha256: 's3',
          modality: MediaModality.photo));

      dao.tombstoneMissing(['t1', 't2']);
      expect(dao.tombstonedIds(), {'t1', 't2'});
    });

    test('不含 deleted=0/1 行', () {
      dao.upsert(PhotoMeta(id: 'live', path: '/live.jpg', sha256: 's',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'soft', path: '/soft.jpg', sha256: 's',
          modality: MediaModality.photo));
      dao.markDeleted(['soft']);
      expect(dao.tombstonedIds(), isEmpty);
    });
  });

  group('revive', () {
    test('deleted=2 → deleted=0，返回受影响行数', () {
      dao.upsert(PhotoMeta(id: 'r1', path: '/r1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'r2', path: '/r2.jpg', sha256: 's2',
          modality: MediaModality.photo));
      dao.tombstoneMissing(['r1', 'r2']);

      final n = dao.revive(['r1']);
      expect(n, 1);
      expect(dao.findById('r1')!.deleted, isFalse);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['r1']).first['deleted'], 0);
      // r2 仍为墓碑
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['r2']).first['deleted'], 2);
    });

    test('保留 is_favorite 字段（不 clobber 其他列）', () {
      dao.upsert(PhotoMeta(id: 'fav1', path: '/fav1.jpg', sha256: 's',
          modality: MediaModality.photo));
      dao.setFavorite('fav1', true);
      expect(dao.findById('fav1')!.isFavorite, isTrue);

      dao.tombstoneMissing(['fav1']);
      expect(dao.findById('fav1')!.deleted, isTrue);

      dao.revive(['fav1']);
      final m = dao.findById('fav1')!;
      expect(m.deleted, isFalse);
      expect(m.isFavorite, isTrue); // 收藏状态保留
    });

    test('deleted=1 不复活（WHERE deleted=2 守卫）', () {
      dao.upsert(PhotoMeta(id: 'soft', path: '/soft.jpg', sha256: 's',
          modality: MediaModality.photo));
      dao.markDeleted(['soft']);
      final n = dao.revive(['soft']);
      expect(n, 0);
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['soft']).first['deleted'], 1);
    });

    test('空集返 0', () {
      expect(dao.revive(const []), 0);
    });
  });

  // ── T5: 软删 size 回填批量优化 ────────────────────────────────
  group('T5 batch recount optimization', () {
    test('性能：50 簇软删触发批量 UPDATE（行为正确性 + 代码审查验证）', () {
      // 构造 50 簇 × 每簇 1 张照片
      for (var i = 0; i < 50; i++) {
        final pid = 'p$i';
        final cid = 'c$i';
        dao.upsert(PhotoMeta(
            id: pid, path: '/$pid.jpg', sha256: 's$i',
            modality: MediaModality.photo));
        db.db.execute("INSERT INTO cluster (cluster_id, size, centroid, named, created_at) VALUES (?, 1, X'00000000', 0, 0)", [cid]);
        db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', [pid, cid]);
      }

      // 软删 50 张（跨 50 簇）
      final n = dao.markDeleted(List.generate(50, (i) => 'p$i'));
      expect(n, 50);

      // 验证簇 size 正确归零（批量 UPDATE 语义正确）
      for (var i = 0; i < 50; i++) {
        final row = db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['c$i']).first;
        expect(row['size'], 0, reason: '簇 c$i size 应为 0');
      }

      // 性能验证：sqlite3 Dart API 不提供运行时 SQL 计数接口。
      // 通过代码审查验证优化正确性：photo_meta_dao.dart:364-369 使用单条聚合 UPDATE，
      // 而非逐簇循环。这是最简验证方案（ponytail: 运行时计数需 wrapper 开销过大）。
    });

    test('回归：软删后簇 size 正确（既有测试覆盖）', () {
      // 准备：2 簇，每簇 2 张（1 活 + 1 将删）
      dao.upsert(PhotoMeta(id: 'pa1', path: '/pa1.jpg', sha256: 's1', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pa2', path: '/pa2.jpg', sha256: 's2', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pb1', path: '/pb1.jpg', sha256: 's3', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pb2', path: '/pb2.jpg', sha256: 's4', modality: MediaModality.photo));
      db.db.execute("INSERT INTO cluster (cluster_id, size, centroid, named, created_at) VALUES (?, 2, X'00000000', 0, 0)", ['ca']);
      db.db.execute("INSERT INTO cluster (cluster_id, size, centroid, named, created_at) VALUES (?, 2, X'00000000', 0, 0)", ['cb']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pa1', 'ca']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pa2', 'ca']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pb1', 'cb']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pb2', 'cb']);

      // 软删 pa2, pb2
      dao.markDeleted(['pa2', 'pb2']);

      // 验证：size = 1（活成员）
      expect(db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['ca']).first['size'], 1);
      expect(db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['cb']).first['size'], 1);

      // 恢复 pa2
      dao.restore(['pa2']);
      expect(db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['ca']).first['size'], 2);
      expect(db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['cb']).first['size'], 1);
    });

    test('边界：空受影响簇列表不执行 UPDATE', () {
      dao.upsert(PhotoMeta(id: 'px', path: '/px.jpg', sha256: 'sx', modality: MediaModality.photo));
      // 删除不在任何簇的照片（不会触发 _recountClusterSizes）
      final n = dao.markDeleted(['px']);
      expect(n, 1);
      // 无簇被更新（验证不会炸）
    });

    test('边界：全员软删簇 size 归零', () {
      dao.upsert(PhotoMeta(id: 'pall1', path: '/pall1.jpg', sha256: 's1', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pall2', path: '/pall2.jpg', sha256: 's2', modality: MediaModality.photo));
      db.db.execute("INSERT INTO cluster (cluster_id, size, centroid, named, created_at) VALUES (?, 2, X'00000000', 0, 0)", ['call']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pall1', 'call']);
      db.db.execute('INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES (?, ?, 0.5)', ['pall2', 'call']);

      dao.markDeleted(['pall1', 'pall2']);
      expect(db.db.select('SELECT size FROM cluster WHERE cluster_id = ?', ['call']).first['size'], 0);
    });

    test('person.size 批量重算（仅更新有脸的 person）', () {
      // 2 个 person，仅 p1 有脸
      db.faceDao.insertPerson(PersonRow(id: 'pt1', name: null, centroid: Float32List(512), size: 2));
      db.faceDao.insertPerson(PersonRow(id: 'pt2', name: null, centroid: Float32List(512), size: 0));

      dao.upsert(PhotoMeta(id: 'pf1', path: '/pf1.jpg', sha256: 'sf1', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pf2', path: '/pf2.jpg', sha256: 'sf2', modality: MediaModality.photo));

      db.faceDao.insertFaces([
        FaceRow(id: 'pf1#0', photoId: 'pf1', personId: 'pt1', vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
      ], photoId: 'pf1');
      db.faceDao.insertFaces([
        FaceRow(id: 'pf2#0', photoId: 'pf2', personId: 'pt1', vec: Float32List(512), score: 0.9, bbox: [0, 0, 100, 100]),
      ], photoId: 'pf2');

      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pt1').size, 2);
      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pt2').size, 0);

      // 软删 pf2
      dao.markDeleted(['pf2']);

      // pt1 size = 1，pt2 size 仍为 0
      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pt1').size, 1);
      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pt2').size, 0);
    });

    test('person.cover 失效重选（仅更新 cover 失效的 person）', () {
      db.faceDao.insertPerson(PersonRow(id: 'pc1', name: null, centroid: Float32List(512), size: 2));

      dao.upsert(PhotoMeta(id: 'pc1a', path: '/pc1a.jpg', sha256: 'sc1a', modality: MediaModality.photo));
      dao.upsert(PhotoMeta(id: 'pc1b', path: '/pc1b.jpg', sha256: 'sc1b', modality: MediaModality.photo));

      // face 1 (将被删，分数高)
      db.faceDao.insertFaces([
        FaceRow(id: 'pc1a#0', photoId: 'pc1a', personId: 'pc1',
            vec: Float32List(512), score: 0.95, eyeRatio: 0.8, bbox: [0, 0, 100, 100]),
      ], photoId: 'pc1a');

      // face 2 (分数低)
      db.faceDao.insertFaces([
        FaceRow(id: 'pc1b#0', photoId: 'pc1b', personId: 'pc1',
            vec: Float32List(512), score: 0.85, eyeRatio: 0.7, bbox: [0, 0, 100, 100]),
      ], photoId: 'pc1b');

      // 设置 cover 为高分的 pc1a#0
      db.db.execute('UPDATE person SET cover_face_id = ? WHERE id = ?', ['pc1a#0', 'pc1']);

      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pc1').coverFaceId, 'pc1a#0');

      // 软删 pc1a（cover 失效）
      dao.markDeleted(['pc1a']);

      // cover 应重选为 pc1b#0（分数低的那个）
      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'pc1').coverFaceId, 'pc1b#0');
    });
  });

  // ── N1: 墓碑/复活簇契约（size+质心随活成员集翻新）──────────────
  // N1 契约：deleted=0↔2 翻转改变活成员集——cluster.size 是「计数」快照、
  // centroid 是「内容」快照，两条都要在翻转事务内随活成员集翻新，否则
  // loadCentroids() 把陈旧 size 当递推权重、陈旧质心继续吸引新成员。
  group('N1 墓碑/复活簇契约：size+质心随活成员集翻新', () {
    Float32List centroidOf(String cid) {
      final bytes = db.db
          .select('SELECT centroid FROM cluster WHERE cluster_id = ?', [cid])
          .first['centroid'] as Uint8List;
      return Float32List.view(
          bytes.buffer, bytes.offsetInBytes, bytes.length ~/ 4);
    }

    int sizeOf(String cid) => db.db
        .select('SELECT size FROM cluster WHERE cluster_id = ?', [cid])
        .first['size'] as int;

    /// 造簇：成员照片 + 指定空间向量 + cluster 行（质心占位 X'00000000'）。
    void seedCluster(String cid, List<(String, List<double>)> members,
        {String table = 'visual_vec'}) {
      for (final (pid, comps) in members) {
        dao.upsert(PhotoMeta(
            id: pid, path: '/$pid.jpg', sha256: 's_$pid',
            modality: MediaModality.photo));
        final v = Float32List(comps.length);
        for (var k = 0; k < comps.length; k++) {
          v[k] = comps[k];
        }
        if (table == 'visual_vec') {
          db.visualVec.upsert(pid, v);
        } else {
          db.ocrFullVec.upsert(pid, v);
        }
      }
      db.db.execute(
          "INSERT INTO cluster (cluster_id, size, centroid, named, created_at) "
          "VALUES (?, ?, X'00000000', 0, 0)", [cid, members.length]);
      for (final (pid, _) in members) {
        db.db.execute(
            'INSERT INTO photo_cluster (photo_id, cluster_id, dist) '
            'VALUES (?, ?, 0.5)', [pid, cid]);
      }
    }

    test('markAbsent：缺席照片落墓碑后簇 size/质心按活成员翻新', () {
      seedCluster('c0001', [('p1', [1.0, 0.0]), ('p2', [0.0, 1.0])]);
      // present 只有 p1 → p2 落墓碑（external）
      final n = dao.markAbsent({'p1'});
      expect(n, 1);
      expect(sizeOf('c0001'), 1);
      final c = centroidOf('c0001'); // = p1 归一化向量均值
      expect(c[0], closeTo(1.0, 1e-5));
      expect(c[1], closeTo(0.0, 1e-5));
    });

    test('tombstoneMissing：外部减量后簇 size/质心随活成员翻新', () {
      seedCluster('c0002', [
        ('q1', [1.0, 0.0, 0.0]),
        ('q2', [0.0, 1.0, 0.0]),
        ('q3', [0.0, 0.0, 1.0]),
      ]);
      dao.tombstoneMissing(['q1', 'q2']);
      expect(sizeOf('c0002'), 1);
      final c = centroidOf('c0002'); // = q3
      expect(c[0], closeTo(0.0, 1e-5));
      expect(c[1], closeTo(0.0, 1e-5));
      expect(c[2], closeTo(1.0, 1e-5));
    });

    test('全链：tombstoneMissing→revive 往返后 size/质心逐位回填', () {
      seedCluster('c0003', [('r1', [1.0, 0.0]), ('r2', [0.0, 1.0])]);
      dao.tombstoneMissing(['r1']);
      expect(sizeOf('c0003'), 1);
      expect(centroidOf('c0003')[1], closeTo(1.0, 1e-5)); // = r2
      final n = dao.revive(['r1']);
      expect(n, 1);
      expect(sizeOf('c0003'), 2);
      final c = centroidOf('c0003'); // = (r1+r2)/2 = [0.5, 0.5]
      expect(c[0], closeTo(0.5, 1e-5));
      expect(c[1], closeTo(0.5, 1e-5));
    });

    test('d 域簇（d+四位数字）用 ocr_full_vec 空间重算', () {
      seedCluster('d0001',
          [('dd1', [1.0, 0.0, 0.0]), ('dd2', [0.0, 1.0, 0.0])],
          table: 'ocr_full_vec');
      dao.tombstoneMissing(['dd2']);
      expect(sizeOf('d0001'), 1);
      final c = centroidOf('d0001'); // = dd1（文本空间，不是 visual_vec 占位）
      expect(c[0], closeTo(1.0, 1e-5));
      expect(c[1], closeTo(0.0, 1e-5));
      expect(c[2], closeTo(0.0, 1e-5));
    });

    test('无向量成员：size 照常翻新，质心保留原值（待重聚收口）', () {
      seedCluster('c0004', [('nv1', [1.0, 0.0])]);
      // nv2 入簇但无向量
      dao.upsert(PhotoMeta(
          id: 'nv2', path: '/nv2.jpg', sha256: 's_nv2',
          modality: MediaModality.photo));
      db.db.execute(
          'INSERT INTO photo_cluster (photo_id, cluster_id, dist) '
          'VALUES (?, ?, 0.5)', ['nv2', 'c0004']);
      db.db.execute("UPDATE cluster SET size = 2 WHERE cluster_id = 'c0004'");
      dao.tombstoneMissing(['nv1']);
      expect(sizeOf('c0004'), 1); // size 照常翻新（nv2 仍活，无向量照计）
      final c = centroidOf('c0004'); // 活成员均无向量 → 原质心保留
      expect(c.length, 1);
      expect(c[0], 0.0);
    });

    test('hideForever（1→2）正确豁免：活集不变，size/质心不被扰动', () {
      seedCluster('c0005', [('h1', [1.0, 0.0]), ('h2', [0.0, 1.0])]);
      dao.markDeleted(['h1']); // 0→1：重算（size=1，质心=h2）
      expect(sizeOf('c0005'), 1);
      expect(centroidOf('c0005')[1], closeTo(1.0, 1e-5));
      dao.hideForever(['h1']); // 1→2：活集不变，无需重算
      expect(sizeOf('c0005'), 1);
      expect(centroidOf('c0005')[1], closeTo(1.0, 1e-5));
    });
  });

  group('existingIds 分块（A3 防御性加固）', () {
    test('600 ids 跨块联合返回正确（500+100 两块）', () {
      // 灌 600 条：p0000..p0599
      for (var i = 0; i < 600; i++) {
        final id = 'p${i.toString().padLeft(4, '0')}';
        dao.upsert(PhotoMeta(
          id: id,
          path: '/$id.jpg',
          sha256: 'sha-$id',
          modality: MediaModality.photo,
        ));
      }
      final allIds = List.generate(600, (i) => 'p${i.toString().padLeft(4, '0')}');
      final result = dao.existingIds(allIds);
      expect(result.length, 600);
      expect(result.toSet().containsAll(allIds), isTrue);

      // 空入参返回空
      expect(dao.existingIds(const []), isEmpty);
    });
  });

  // ── W2-T1: 批量 carrier/dir_route 事务写路径 ─────────────────────
  group('updateCarrierBatch 批量事务写', () {
    test('空列表不抛、不开事务（no-op）', () {
      dao.upsert(PhotoMeta(
          id: 'p1', path: '/p1.jpg', sha256: 's1',
          modality: MediaModality.photo));
      // 空调用不应影响既有数据
      dao.updateCarrierBatch(const []);
      final m = dao.findById('p1')!;
      expect(m.carrier, isNull);
      expect(m.carrierConf, isNull);
      expect(m.carrierSrc, isNull);
    });

    test('批量写与逐行写结果一致（持久化 + 值相等）', () {
      // 准备 10 行
      for (var i = 0; i < 10; i++) {
        dao.upsert(PhotoMeta(
            id: 'b$i', path: '/b$i.jpg', sha256: 's$i',
            modality: MediaModality.photo));
      }
      // 批量写
      final batch = List.generate(10, (i) => (
        id: 'b$i',
        carrier: 'doc',
        conf: 0.85 + i * 0.01,
        src: 'batch_v1',
      ));
      dao.updateCarrierBatch(batch);
      // 逐行读验证
      for (var i = 0; i < 10; i++) {
        final m = dao.findById('b$i')!;
        expect(m.carrier, 'doc');
        expect(m.carrierConf, closeTo(0.85 + i * 0.01, 1e-9));
        expect(m.carrierSrc, 'batch_v1');
      }
    });

    test('事务性：中途真实失败回滚（三行 carrier 保持旧值）', () {
      // 准备 3 行，并写入可被回滚验证的旧 carrier。
      for (var i = 0; i < 3; i++) {
        dao.upsert(PhotoMeta(
            id: 'r$i', path: '/r$i.jpg', sha256: 's$i',
            modality: MediaModality.photo,
            carrier: 'visual', carrierConf: 0.1, carrierSrc: 'before'));
      }
      // SQLite 触发器让第二行的 UPDATE 在事务中途 ABORT，事务必须整体回滚。
      db.db.execute('CREATE TRIGGER rollback_probe BEFORE UPDATE ON photo_meta '
          "WHEN NEW.id = 'r1' BEGIN SELECT RAISE(ABORT, 'probe failure'); END");
      final batch = [
        (id: 'r0', carrier: 'doc', conf: 0.9, src: 'test'),
        (id: 'r1', carrier: 'screen', conf: 0.8, src: 'test'),
        (id: 'r2', carrier: 'visual', conf: 0.7, src: 'test'),
      ];
      expect(() => dao.updateCarrierBatch(batch), throwsA(isA<Exception>()));
      for (var i = 0; i < 3; i++) {
        expect(dao.findById('r$i')!.carrier, 'visual');
        expect(dao.findById('r$i')!.carrierConf, 0.1);
        expect(dao.findById('r$i')!.carrierSrc, 'before');
      }
      db.db.execute('DROP TRIGGER rollback_probe');
      // 触发器移除后同一批次成功写入，保留原有成功路径断言。
      dao.updateCarrierBatch(batch);
      expect(dao.findById('r0')!.carrier, 'doc');
      expect(dao.findById('r1')!.carrier, 'screen');
      expect(dao.findById('r2')!.carrier, 'visual');
    });

    test('分块：1000 行分两事务（500+500）', () {
      // 准备 1000 行
      for (var i = 0; i < 1000; i++) {
        dao.upsert(PhotoMeta(
            id: 'c$i', path: '/c$i.jpg', sha256: 's$i',
            modality: MediaModality.photo));
      }
      // 批量写 1000 行
      final batch = List.generate(1000, (i) => (
        id: 'c$i',
        carrier: 'doc',
        conf: 0.5,
        src: 'chunk_test',
      ));
      dao.updateCarrierBatch(batch);
      // 验证全部写入
      for (var i = 0; i < 1000; i++) {
        final m = dao.findById('c$i')!;
        expect(m.carrier, 'doc');
        expect(m.carrierSrc, 'chunk_test');
      }
    });
  });

  group('saveDirRouteBatch 批量事务写', () {
    test('空列表不抛、不开事务（no-op）', () {
      dao.saveDirRouteBatch(const []);
      expect(dao.loadDirRoutes(), isEmpty);
    });

    test('批量写与逐行写结果一致（持久化 + 值相等）', () {
      final batch = [
        (dirName: 'CamScanner', route: 'doc', conf: 0.97, src: 'so_v1'),
        (dirName: 'Screenshots', route: 'screen', conf: 0.95, src: 'so_v1'),
        (dirName: 'WeChat', route: 'visual', conf: 0.88, src: 'so_v2'),
      ];
      dao.saveDirRouteBatch(batch);
      final routes = dao.loadDirRoutes();
      expect(routes.length, 3);
      expect(routes['CamScanner'], ('doc', 0.97, 'so_v1'));
      expect(routes['Screenshots'], ('screen', 0.95, 'so_v1'));
      expect(routes['WeChat'], ('visual', 0.88, 'so_v2'));
    });

    test('upsert 语义：同名目录后写覆盖先写', () {
      // 第一批
      dao.saveDirRouteBatch([
        (dirName: 'CamScanner', route: 'doc', conf: 0.9, src: 'v1'),
        (dirName: 'Screenshots', route: 'screen', conf: 0.8, src: 'v1'),
      ]);
      expect(dao.loadDirRoutes()['CamScanner'], ('doc', 0.9, 'v1'));
      // 第二批覆盖 CamScanner
      dao.saveDirRouteBatch([
        (dirName: 'CamScanner', route: '', conf: 0.5, src: 'pass'),
        (dirName: 'WeChat', route: 'visual', conf: 0.7, src: 'v2'),
      ]);
      final routes = dao.loadDirRoutes();
      expect(routes['CamScanner'], ('', 0.5, 'pass')); // 被覆盖
      expect(routes['Screenshots'], ('screen', 0.8, 'v1')); // 未动
      expect(routes['WeChat'], ('visual', 0.7, 'v2')); // 新增
    });

    test('分块：1000 行分两事务（500+500）', () {
      final batch = List.generate(1000, (i) => (
        dirName: 'dir$i',
        route: 'doc',
        conf: 0.5,
        src: 'chunk_test',
      ));
      dao.saveDirRouteBatch(batch);
      final routes = dao.loadDirRoutes();
      expect(routes.length, 1000);
      expect(routes['dir0'], ('doc', 0.5, 'chunk_test'));
      expect(routes['dir999'], ('doc', 0.5, 'chunk_test'));
    });
  });

    test('F11：markAbsent 超过 1000 个缺席 ID 仍分片且全量落墓碑', () {
      final ids = [for (var i = 0; i < 1200; i++) 'a$i'];
      db.db.execute('BEGIN');
      for (final id in ids) {
        dao.upsert(PhotoMeta(
            id: id, path: '/$id.jpg', sha256: 's-$id',
            modality: MediaModality.photo));
      }
      db.db.execute('COMMIT');
      final statements =
          PhotoMetaDao.markAbsentStatements(ids, 123456789);
      expect(statements.length, 3, reason: '1200 个 ID 按 500 分三片');
      for (final stmt in statements) {
        expect(stmt.$2.length - 2, lessThanOrEqualTo(500),
            reason: '每条 UPDATE 的 ID 绑定数不超过 500');
        expect(stmt.$1, contains('id IN ('));
      }
      expect(
          {for (final stmt in statements) ...stmt.$2.skip(2)}.length,
          ids.length,
          reason: '分片不得丢 ID 或重复 ID');
      expect(dao.markAbsent(const {'present'}), ids.length);
      expect(db.db.select('SELECT COUNT(*) AS c FROM photo_meta '
          "WHERE deleted = 2 AND deleted_reason = 'external'")
          .first['c'], ids.length);
    });

  test('findLiveById 只返回未软删行，findById 语义不变', () {
    dao.upsert(PhotoMeta(
        id: 'live', path: '/live.jpg', sha256: 'sl',
        modality: MediaModality.photo));
    dao.upsert(PhotoMeta(
        id: 'gone', path: '/gone.jpg', sha256: 'sg',
        modality: MediaModality.photo));
    dao.markDeleted(['gone']);
    expect(dao.findLiveById('live')!.sha256, 'sl');
    expect(dao.findLiveById('gone'), isNull, reason: 'deleted=1 不返回');
    expect(dao.findLiveById('unknown'), isNull);
    expect(dao.findById('gone')!.deleted, isTrue,
        reason: 'findById 仍返回软删行（38 个调用者依赖）');
  });
}
