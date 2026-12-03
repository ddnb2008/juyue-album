library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart' show ClusterRow;
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/library_greeting.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;

import 'tool_query_test_helpers.dart' as h;
import '../helpers/db_kit.dart';

void main() {
  final now = DateTime(2026, 10, 8);

  test('空库：引导先去扫描', () {
    final s = libraryGreeting(photos: 0, clusters: 0, events: 0, now: now);
    expect(s, contains('扫描'));
    expect(s, kEmptyLibraryScanHint);
    expect(s,
        '相册还是空的——先到相册页点「扫描照片」入库，完成后我再来帮你整理。');
    expect(greetingIsEmptyLibrary(s), isTrue);
    expect(
        greetingIsEmptyLibrary(
            libraryGreeting(photos: 1, clusters: 0, events: 0, now: now)),
        isFalse);
  });

  test('B1-1：activeClusters=0 不报分类数，空库引导不变', () {
    final s = libraryGreeting(
        photos: 552, clusters: 3, events: 1, now: now, activeClusters: 0);
    expect(s, isNot(contains('个分类')));
    final empty = libraryGreeting(
        photos: 0, clusters: 3, events: 1, now: now, activeClusters: 0);
    expect(empty, contains('扫描'));
  });

  test('有图有簇有事件：三段计数齐全', () {
    final s = libraryGreeting(photos: 552, clusters: 40, events: 12, now: now);
    expect(s, contains('552'));
    expect(s, contains('40'));
    expect(s, contains('12'));
    expect(s, contains('从哪里开始'));
  });

  test('部分缺省不出现 0 段', () {
    final s = libraryGreeting(photos: 552, clusters: 0, events: 3, now: now);
    expect(s, isNot(contains('0 个')));
  });

  test('unnamedPeople=0 不征询', () {
    final s = libraryGreeting(
        photos: 10, clusters: 3, events: 1, now: DateTime(2026, 10, 18, 10));
    expect(s.contains('人物'), isFalse);
  });

  test('unnamedPeople>0 追加征询句', () {
    final s = libraryGreeting(
        photos: 10,
        clusters: 3,
        events: 1,
        now: DateTime(2026, 10, 18, 10),
        unnamedPeople: 2);
    expect(s, contains('2 位常出现的人物'));
    expect(s, contains('这是'));
  });

  // B1-1：provider 分类数按活成员簇计（软删照片不参团）。
  test('provider 只数有活成员的簇，软删成员簇不报分类数', () async {
    final dir = Directory.systemTemp.createTempSync('greeting_active_cluster');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = AppDatabase.openAt(
        File('${dir.path}${Platform.pathSeparator}album.db'));
    addTearDown(db.close);
    for (final id in ['g1', 'g2', 'g3']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id, path: '/tmp/$id.jpg', sha256: 'sha-$id',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.clusterDao.replaceAll([
      (const ClusterRow(clusterId: 'gc1', name: '甲', size: 1, named: 1),
          Float32List.fromList([0.0]),
          [(DateTime.now().millisecondsSinceEpoch.toString(), 0.0)]),
      (const ClusterRow(clusterId: 'gc2', name: '乙', size: 1, named: 1),
          Float32List.fromList([0.0]),
          [(DateTime.now().millisecondsSinceEpoch.toString(), 0.0)]),
    ]);
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('g1','gc1',0),('g2','gc1',0),('g3','gc2',0)");
    db.photoMeta.markDeleted(['g3']);
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    final greeting = await container.read(libraryGreetingProvider.future);
    expect(greeting, contains('1 个分类'));
    expect(greeting, isNot(contains('2 个分类')));
  });

  test('B1-4：provider 零活成员簇不计入分类数（空库问候原文不变）', () async {
    final dir = Directory.systemTemp.createTempSync('greeting_zero_active_cluster');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = AppDatabase.openAt(
        File('${dir.path}${Platform.pathSeparator}album.db'));
    addTearDown(db.close);
    for (final id in ['g1', 'g2']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id, path: '/tmp/$id.jpg', sha256: 'sha-$id',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
    db.clusterDao.replaceAll([
      (const ClusterRow(clusterId: 'gc1', name: '甲', size: 1, named: 1),
          Float32List.fromList([0.0]),
          [(DateTime.now().millisecondsSinceEpoch.toString(), 0.0)]),
      (const ClusterRow(clusterId: 'gc2', name: '乙', size: 1, named: 1),
          Float32List.fromList([0.0]),
          [(DateTime.now().millisecondsSinceEpoch.toString(), 0.0)]),
    ]);
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('g1','gc1',0),('g2','gc2',0)");
    db.photoMeta.markDeleted(['g1']);
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    final greeting = await container.read(libraryGreetingProvider.future);
    expect(greeting, contains('1 个分类'));
    expect(greeting, isNot(contains('2 个分类')));

    db.photoMeta.markDeleted(['g2']);
    final emptyLiteral = libraryGreeting(
      photos: 0, clusters: 2, events: 0, now: now, activeClusters: 0);
    expect(emptyLiteral, kEmptyLibraryScanHint);
  });

  // face_ask 只问一次 gate 测试（Provider 级）
  group('face_ask gate', () {
    late AppDatabase db;
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('library_greeting_gate_test');
      db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));
    });

    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('首次读取写入 face_ask 键，二次读取不再征询', () async {
      // Seed: 5 photos + 1 unnamed person with size=5 and 5 live photos with faces
      for (var i = 0; i < 5; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'photo$i',
          path: '/tmp/photo$i.jpg',
          sha256: 'sha$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
      }
      db.faceDao.insertPerson(PersonRow(
        id: 'p0001',
        centroid: Float32List(512),
        size: 5,
      ));
      for (var i = 0; i < 5; i++) {
        db.faceDao.insertFaces([
          FaceRow(
            id: 'face$i',
            photoId: 'photo$i',
            personId: 'p0001',
            vec: Float32List(512),
            score: 0.9,
            bbox: [0, 0, 100, 100],
          ),
        ], photoId: 'photo$i');
      }

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);

      // First read: should contain 征询 sentence
      final first = await container.read(libraryGreetingProvider.future);
      expect(first, contains('还没名字'));
      expect(db.agentMemory.get('face_ask:p0001'), '1');

      // Invalidate and re-read: should NOT contain 征询
      container.invalidate(libraryGreetingProvider);
      final second = await container.read(libraryGreetingProvider.future);
      expect(second.contains('还没名字'), isFalse);
    });

    test('libraryGreetingProvider 过滤 __unassigned__', () async {
      // Seed: 1 real person + __unassigned__
      for (var i = 0; i < 5; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'photo$i',
          path: '/tmp/photo$i.jpg',
          sha256: 'sha$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
      }
      db.faceDao.insertPerson(PersonRow(
        id: 'p0001',
        centroid: Float32List(512),
        size: 5,
      ));
      for (var i = 0; i < 5; i++) {
        db.faceDao.insertFaces([
          FaceRow(
            id: 'face$i',
            photoId: 'photo$i',
            personId: 'p0001',
            vec: Float32List(512),
            score: 0.9,
            bbox: [0, 0, 100, 100],
          ),
        ], photoId: 'photo$i');
      }

      // Create __unassigned__ with 5 photos (would trigger 征询 if not filtered)
      db.faceDao.insertPerson(PersonRow(
        id: '__unassigned__',
        centroid: Float32List(512),
        size: 5,
      ));
      for (var i = 0; i < 5; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'unassigned$i',
          path: '/tmp/unassigned$i.jpg',
          sha256: 'sha_unassigned$i',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16),
        ));
        db.faceDao.insertFaces([
          FaceRow(
            id: 'unassigned_face$i',
            photoId: 'unassigned$i',
            personId: '__unassigned__',
            vec: Float32List(512),
            score: 0.9,
            bbox: [0, 0, 100, 100],
          ),
        ], photoId: 'unassigned$i');
      }

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);

      final greeting = await container.read(libraryGreetingProvider.future);
      // Should only 征询 p0001 (real person), not __unassigned__
      expect(greeting, contains('1 位常出现的人物'));
      expect(db.agentMemory.get('face_ask:p0001'), '1');
      expect(db.agentMemory.get('face_ask:__unassigned__'), isNull);
    });

    // R2-8：单张九宫格证件照（9 脸 1 照，存量 person.size=9=脸数）不征询——
    // 门按照片数判「常出现」（照片数 ≥5 的正例由上方「首次读取写入 face_ask
    // 键」用例覆盖：5 照 5 脸 size=5）。
    test('R2-8：9 脸 1 照 size=9 未命名人物不征询', () async {
      db.photoMeta.upsert(PhotoMeta(
          id: 'photo9', path: '/tmp/photo9.jpg', sha256: 'sha9',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
      db.faceDao.insertPerson(PersonRow(
          id: 'p0009', centroid: Float32List(512), size: 9));
      db.faceDao.insertFaces([
        for (var i = 0; i < 9; i++)
          FaceRow(
              id: 'gate9_$i',
              photoId: 'photo9',
              personId: 'p0009',
              vec: Float32List(512),
              score: 0.9,
              bbox: [0, 0, 100, 100]),
      ], photoId: 'photo9');

      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);

      final greeting = await container.read(libraryGreetingProvider.future);
      expect(greeting.contains('还没名字'), isFalse,
          reason: 'photoIdsOfPerson=1 < 5，不够「常出现」');
      expect(db.agentMemory.get('face_ask:p0009'), isNull);
    });
  });


  // ---- P6：空态问候统计改 SQL（征询门一条 SQL / 照片簇数标量 COUNT）----
  group('P6 空态问候统计', () {
    late AppDatabase db;
    setUp(() => db = tempDb());

    /// 合成人物：[photos] 张活照片各 1 张正脸。
    void seedPerson(String id, String? name, int photos) {
      db.faceDao.insertPerson(PersonRow(
          id: id, name: name, centroid: Float32List(512), size: photos));
      for (var k = 0; k < photos; k++) {
        final pid = 'ph_${id}_$k';
        db.photoMeta.upsert(testPhotoMeta(pid));
        db.faceDao.insertFaces([
          h.makeFace('f_${id}_$k', pid, id, eyeRatio: 0.3),
        ], photoId: pid);
      }
    }

    test('provider 征询名单与旧口径一致：未命名、≥5 张活照片、按规模降序取前 3',
        () async {
      seedPerson('p0001', null, 5);
      seedPerson('p0002', null, 9);
      seedPerson('p0003', null, 7);
      seedPerson('p0004', null, 3);
      seedPerson('p0005', '甲', 6);
      seedPerson('p0006', '乙', 8);
      seedPerson('__unassigned__', null, 10);
      // 旧口径参照（P6 之前的 provider 逐行搬入；在 provider 写键之前算）。
      final legacy = db.faceDao
          .listPersons()
          .where((p) => p.id != '__unassigned__')
          .where((p) =>
              p.name == null &&
              db.faceDao.photoIdsOfPerson(p.id).length >= 5)
          .where((p) => db.agentMemory.get('face_ask:${p.id}') == null)
          .take(3)
          .toList();
      expect([for (final p in legacy) p.id], ['p0002', 'p0003', 'p0001']);
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);
      final greeting = await container.read(libraryGreetingProvider.future);
      expect(greeting, contains('常出现的人物'));
      expect(greeting, contains('3 位'));
      for (final p in legacy) {
        expect(db.agentMemory.get('face_ask:${p.id}'), '1');
      }
      expect(db.agentMemory.countLike('face_ask:'), 3, reason: 'face_ask 键恰三条');
      expect(db.agentMemory.get('face_ask:p0004'), isNull);
      expect(db.agentMemory.get('face_ask:p0005'), isNull);
      expect(db.agentMemory.get('face_ask:__unassigned__'), isNull);
    });

    test('2,000 人物 + 20,000 照片合成库：provider 300 毫秒内', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final blob = VecStore.encodeFloat32(Float32List(512));
      db.db.execute('BEGIN');
      for (var i = 0; i < 2000; i++) {
        final pid = 'p${(i + 1).toString().padLeft(4, '0')}';
        db.db.execute(
            'INSERT INTO person (id, name, centroid, size, cover_face_id, user_touched, created_at, updated_at) '
            'VALUES (?, NULL, ?, 10, NULL, 0, ?, ?)',
            [pid, blob, now, now]);
        for (var k = 0; k < 10; k++) {
          final photo = 'ph_${i}_$k';
          db.db.execute(
              'INSERT INTO photo_meta (id, path, sha256, modality, created_at) VALUES (?, ?, ?, ?, ?)',
              [photo, '/tmp/$photo.jpg', 'sha-$photo', 'photo', now]);
          db.db.execute(
              'INSERT INTO face (id, photo_id, person_id, vec, score, x1, y1, x2, y2, aligned_path, eye_ratio, created_at) '
              'VALUES (?, ?, ?, ?, 0.9, 0, 0, 100, 100, NULL, 0.3, ?)',
              ['f_$photo', photo, pid, blob, now]);
        }
      }
      db.db.execute('COMMIT');
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      ]);
      addTearDown(container.dispose);
      final sw = Stopwatch()..start();
      final greeting = await container.read(libraryGreetingProvider.future);
      sw.stop();
      // ignore: avoid_print
      print('[greeting-bench] 2000 persons x 10 photos ${sw.elapsedMilliseconds}ms');
      expect(greeting, contains('常出现的人物'));
      expect(sw.elapsedMilliseconds, lessThanOrEqualTo(300));
    });
  });
}
