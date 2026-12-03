/// P5：人物名册一次 SQL（livePeopleLite）——与 livePersons 口径逐项一致、
/// list_people 张数按照片口径、2,000 人物合成库 250 毫秒内。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/agent/tool_impl_people.dart';

import 'tool_query_test_helpers.dart' as h;
import '../helpers/db_kit.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = tempDb());

  /// 合成人物：[photoCount] 张活照片，各 1 张脸（首张可多脸）；正脸 eye_ratio 0.3。
  void seedPerson(String id, String? name, int photoCount,
      {double eyeRatio = 0.3, int facesOnFirst = 1}) {
    final faces = photoCount + facesOnFirst - 1;
    db.faceDao.insertPerson(
        PersonRow(id: id, name: name, centroid: Float32List(512), size: faces));
    for (var k = 0; k < photoCount; k++) {
      final pid = 'ph_${id}_$k';
      db.photoMeta.upsert(h.makePhoto(pid));
      db.faceDao.insertFaces([
        for (var f = 0; f < (k == 0 ? facesOnFirst : 1); f++)
          h.makeFace('f_${id}_${k}_$f', pid, id, eyeRatio: eyeRatio),
      ], photoId: pid);
    }
  }

  test('livePeopleLite 与 livePersons 口径一致：侧脸、全删、未分配三种都排除，张数为活照片数',
      () {
    seedPerson('pA', '甲', 4);
    seedPerson('pB', null, 2, eyeRatio: 0.1); // 只有侧脸
    seedPerson('pC', null, 2); // 照片全部软删
    db.photoMeta.markDeleted(['ph_pC_0', 'ph_pC_1']);
    seedPerson('__unassigned__', null, 1);
    seedPerson('pD', '乙', 2, facesOnFirst: 2); // 2 张照片、3 张脸
    final lite = db.faceDao.livePeopleLite();
    final legacy = [
      for (final p in db.faceDao.livePersons())
        (p.id, p.name, db.faceDao.photoIdsOfPerson(p.id).length),
    ];
    final ids = [for (final e in lite) e.$1];
    expect(lite, legacy, reason: '顺序与三元组逐项一致（含并列顺序）');
    expect(ids, containsAll(['pA', 'pD']));
    expect(ids, isNot(contains('pB')));
    expect(ids, isNot(contains('pC')));
    expect(ids, isNot(contains('__unassigned__')));
    expect(lite.firstWhere((e) => e.$1 == 'pA').$3, 4);
    expect(lite.firstWhere((e) => e.$1 == 'pD').$3, 2,
        reason: '照片口径：3 脸 2 照片报 2 张');
  });

  test('list_people 行数与张数按照片口径（与 livePersons 逐项一致）', () async {
    seedPerson('pA', '甲', 4);
    seedPerson('pB', null, 2, eyeRatio: 0.1);
    seedPerson('pD', '乙', 2, facesOnFirst: 2);
    final legacy = [
      for (final p in db.faceDao.livePersons())
        (p.id, p.name, db.faceDao.photoIdsOfPerson(p.id).length),
    ];
    final def = peopleTools.firstWhere((t) => t.name == 'list_people');
    final out = await def.handler({}, h.toolDeps(db));
    expect(out.text, contains('共 ${legacy.length} 位人物'));
    for (final (id, name, n) in legacy) {
      expect(out.text, contains('$id | $name | $n 张'));
    }
    expect(out.text, contains('pD | 乙 | 2 张'));
    expect(out.text, isNot(contains('pD | 乙 | 3 张')));
  });

  test('2,000 人物合成库：list_people 250 毫秒内', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final blob = VecStore.encodeFloat32(Float32List(512));
    db.db.execute('BEGIN');
    for (var i = 0; i < 2000; i++) {
      final pid = 'p${(i + 1).toString().padLeft(4, '0')}';
      db.db.execute(
          'INSERT INTO person (id, name, centroid, size, cover_face_id, user_touched, created_at, updated_at) '
          'VALUES (?, NULL, ?, 2, NULL, 0, ?, ?)',
          [pid, blob, now, now]);
      for (var k = 0; k < 2; k++) {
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
    final def = peopleTools.firstWhere((t) => t.name == 'list_people');
    final sw = Stopwatch()..start();
    final out = await def.handler({}, h.toolDeps(db));
    sw.stop();
    // ignore: avoid_print
    print('[people-bench] 2000 persons x 2 photos list_people ${sw.elapsedMilliseconds}ms');
    expect(out.text, contains('共 2000 位人物'));
    expect(sw.elapsedMilliseconds, lessThanOrEqualTo(250));
  });
}
