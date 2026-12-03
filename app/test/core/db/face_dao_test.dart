library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';

import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;
  setUp(() {
    db = tempDb();
  });

  Float32List v(double x) => Float32List.fromList(List.filled(512, x));

  test('person 插入/更新/命名/编号递增', () {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: null, centroid: v(0.1), size: 3, coverFaceId: null));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: '小明', centroid: v(0.2), size: 5, coverFaceId: null));
    expect(db.faceDao.listPersons().length, 2);
    expect(db.faceDao.nextPersonNumber(), 3);
    db.faceDao.updatePerson('p0001', centroid: v(0.3), size: 4, coverFaceId: 'f1');
    db.faceDao.setPersonName('p0001', '妈妈');
    final p = db.faceDao.listPersons().firstWhere((e) => e.id == 'p0001');
    expect(p.name, '妈妈');
    expect(p.size, 4);
  });

  test('face 行写入与按人/按片查询，软删过滤', () {
    db.photoMeta.upsert(testPhotoMeta('pA'));
    db.faceDao.insertFaces([
      FaceRow(
          id: 'pA#0', photoId: 'pA', personId: 'p0001', vec: v(0.5),
          score: 0.9, bbox: [1, 2, 3, 4], alignedPath: '/tmp/a.jpg'),
      FaceRow(
          id: 'pA#1', photoId: 'pA', personId: 'p0002', vec: v(0.6),
          score: 0.8, bbox: [5, 6, 7, 8], alignedPath: null),
    ], photoId: 'pA');
    expect(db.faceDao.facesOfPerson('p0001').length, 1);
    expect(db.faceDao.photoIdsOfPerson('p0001'), {'pA'});
    // 同片重跑 → 旧行清空（幂等）。
    db.faceDao.deleteFacesOfPhoto('pA');
    expect(db.faceDao.facesOfPerson('p0001'), isEmpty);
  });

  test('face_meta 扫描标记与 wipe', () {
    expect(db.faceDao.faceMetaIds(), isEmpty);
    db.faceDao.upsertMeta(FaceMetaRow(photoId: 'pA', status: 'done', nFaces: 2));
    expect(db.faceDao.faceMetaIds(), {'pA'});
    db.faceDao.wipe();
    expect(db.faceDao.faceMetaIds(), isEmpty);
  });

  test('listAllFaces excludes faces of soft-deleted photos', () {
    db.photoMeta.upsert(testPhotoMeta('alive1'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'dead1', path: '/tmp/dead1.jpg', sha256: 'abcdead1', modality: MediaModality.photo, deleted: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: null, centroid: v(0.1), size: 2));
    db.faceDao.insertFaces([
      FaceRow(id: 'alive1#0', photoId: 'alive1', personId: 'p0001',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'alive1');
    db.faceDao.insertFaces([
      FaceRow(id: 'dead1#0', photoId: 'dead1', personId: 'p0001',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100]),
    ], photoId: 'dead1');
    final all = db.faceDao.listAllFaces();
    expect(all.map((f) => f.id), contains('alive1#0'));
    expect(all.map((f) => f.id), isNot(contains('dead1#0')));
  });

  test('facesOfPerson excludes faces of soft-deleted photos', () {
    db.photoMeta.upsert(testPhotoMeta('alive2'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'dead2', path: '/tmp/dead2.jpg', sha256: 'abcdead2', modality: MediaModality.photo, deleted: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: null, centroid: v(0.2), size: 2));
    db.faceDao.insertFaces([
      FaceRow(id: 'alive2#0', photoId: 'alive2', personId: 'p0002',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'alive2');
    db.faceDao.insertFaces([
      FaceRow(id: 'dead2#0', photoId: 'dead2', personId: 'p0002',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100]),
    ], photoId: 'dead2');
    final faces = db.faceDao.facesOfPerson('p0002');
    expect(faces.map((f) => f.photoId), contains('alive2'));
    expect(faces.map((f) => f.photoId), isNot(contains('dead2')));
  });

  test('hasFrontalFace excludes faces of soft-deleted photos', () {
    db.photoMeta.upsert(testPhotoMeta('alive3'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'dead3', path: '/tmp/dead3.jpg', sha256: 'abcdead3', modality: MediaModality.photo, deleted: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0003', name: null, centroid: v(0.3), size: 2));
    db.faceDao.insertFaces([
      FaceRow(id: 'alive3#0', photoId: 'alive3', personId: 'p0003',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.10),
    ], photoId: 'alive3');
    db.faceDao.insertFaces([
      FaceRow(id: 'dead3#0', photoId: 'dead3', personId: 'p0003',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100], eyeRatio: 0.30),
    ], photoId: 'dead3');
    expect(db.faceDao.hasFrontalFace('p0003'), isFalse);
  });

  test('mergePersons transaction ensures atomic replacement', () {
    db.photoMeta.upsert(testPhotoMeta('tx1'));
    db.photoMeta.upsert(testPhotoMeta('tx2'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0030', name: 'Alice', centroid: v(0.1), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0031', name: 'Bob', centroid: v(0.2), size: 1));
    db.faceDao.insertFaces([
      FaceRow(id: 'tx1#0', photoId: 'tx1', personId: 'p0030',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'tx1');
    db.faceDao.insertFaces([
      FaceRow(id: 'tx2#0', photoId: 'tx2', personId: 'p0031',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100]),
    ], photoId: 'tx2');

    // 合并前状态
    expect(db.faceDao.listPersons().length, 2);
    expect(db.faceDao.faceById('tx1#0').personId, 'p0030');
    expect(db.faceDao.faceById('tx2#0').personId, 'p0031');

    // 执行合并
    db.faceDao.mergePersons(keepId: 'p0030', dropId: 'p0031');

    // 验证事务成功后的最终状态：所有变更原子生效
    final persons = db.faceDao.listPersons();
    expect(persons.length, 1);
    expect(persons.first.id, 'p0030');
    expect(persons.first.name, 'Alice');
    expect(persons.first.size, 2); // size 正确重算
    expect(db.faceDao.faceById('tx1#0').personId, 'p0030');
    expect(db.faceDao.faceById('tx2#0').personId, 'p0030'); // 脸已迁移
  });

  test('mergePersons moves all faces and deletes drop row', () {
    db.photoMeta.upsert(testPhotoMeta('m1'));
    db.photoMeta.upsert(testPhotoMeta('m2'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0020', name: null, centroid: v(0.1), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0021', name: null, centroid: v(0.2), size: 1));
    db.faceDao.insertFaces([
      FaceRow(id: 'm1#0', photoId: 'm1', personId: 'p0020',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'm1');
    db.faceDao.insertFaces([
      FaceRow(id: 'm2#0', photoId: 'm2', personId: 'p0021',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100]),
    ], photoId: 'm2');
    db.faceDao.mergePersons(keepId: 'p0020', dropId: 'p0021');
    // p0021 行删除
    expect(db.faceDao.listPersons().map((p) => p.id), isNot(contains('p0021')));
    // p0020 size=2
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0020').size, 2);
    // m2#0 的 person_id=p0020
    expect(db.faceDao.faceById('m2#0').personId, 'p0020');
  });

  test('listPersons 命名优先+规模降序', () {
    // 插入 3 人：未命名大(10)、命名小(2)、未命名中(5)
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', centroid: v(0.1), size: 10));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: '小明', centroid: v(0.2), size: 2));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0003', centroid: v(0.3), size: 5));

    final persons = db.faceDao.listPersons();
    expect(persons.length, 3);
    // 命名的小明（size=2）应排在未命名大人物前面
    expect(persons[0].id, 'p0002'); // 小明 size=2
    expect(persons[1].id, 'p0001'); // 未命名 size=10
    expect(persons[2].id, 'p0003'); // 未命名 size=5
  });

  test('listPersons 全未命名=纯规模降序（向后兼容）', () {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', centroid: v(0.1), size: 5));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', centroid: v(0.2), size: 10));
    final persons = db.faceDao.listPersons();
    expect(persons[0].id, 'p0002'); // size=10 在前
    expect(persons[1].id, 'p0001'); // size=5 在后
  });

  test('userTouched 可选构造/读写/迁移旧行默认 false', () {
    // 旧构造点零改动编译且默认 false。
    db.faceDao.insertPerson(PersonRow(
        id: 'p1001', centroid: v(0.1), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1002', centroid: v(0.2), size: 1, userTouched: true));
    var persons = {for (final p in db.faceDao.listPersons()) p.id: p};
    expect(persons['p1001']!.userTouched, isFalse);
    expect(persons['p1002']!.userTouched, isTrue,
        reason: '构造期标记必须落库并能经 listPersons 读回');

    // insertPerson 可选覆盖参数与 markPersonUserTouched 后置更新。
    db.faceDao.insertPerson(PersonRow(
        id: 'p1003', centroid: v(0.3), size: 1), userTouched: true);
    db.faceDao.markPersonUserTouched('p1001');
    persons = {for (final p in db.faceDao.listPersons()) p.id: p};
    expect(persons['p1003']!.userTouched, isTrue);
    expect(persons['p1001']!.userTouched, isTrue);

    // updatePerson 可选 userTouched（仅测试该可选参数确实生效）。
    db.faceDao.updatePerson('p1003', userTouched: false);
    expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p1003').userTouched,
        isFalse);
  });

  test('moveFaceToPerson enforceUserTouched：源或目标被标记即拒绝且不写库', () {
    db.photoMeta.upsert(testPhotoMeta('touchedMove'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1010', centroid: v(0.1), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1011', centroid: v(0.2), size: 1, userTouched: true));
    db.faceDao.insertFaces([
      FaceRow(id: 'touchedMove#0', photoId: 'touchedMove', personId: 'p1010',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'touchedMove');

    // 目标被标记：拒绝。
    expect(() => db.faceDao.moveFaceToPerson('touchedMove#0', 'p1011',
        enforceUserTouched: true), throwsStateError);
    expect(db.faceDao.faceById('touchedMove#0').personId, 'p1010',
        reason: '被拒的挪脸不得写库');

    // 源被标记：拒绝。
    db.faceDao.markPersonUserTouched('p1010');
    expect(() => db.faceDao.moveFaceToPerson('touchedMove#0', 'p1011',
        enforceUserTouched: true), throwsStateError);

    // 默认 false 保留用户动作：照常挪动。
    db.faceDao.moveFaceToPerson('touchedMove#0', 'p1011');
    expect(db.faceDao.faceById('touchedMove#0').personId, 'p1011');
  });

  test('deletePerson enforceUserTouched：标记行保留壳，默认删除', () {
    db.faceDao.insertPerson(PersonRow(
        id: 'p1020', centroid: v(0.1), size: 1, userTouched: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1021', centroid: v(0.2), size: 1));
    db.faceDao.deletePerson('p1020', enforceUserTouched: true);
    expect(db.faceDao.listPersons().map((p) => p.id), contains('p1020'));
    db.faceDao.deletePerson('p1021', enforceUserTouched: true);
    expect(db.faceDao.listPersons().map((p) => p.id), isNot(contains('p1021')));
    db.faceDao.deletePerson('p1020');
    expect(db.faceDao.listPersons(), isEmpty, reason: '默认语义不变');
  });

  test('mergePersons markUserTouched：用户合并置位；失败整体回滚', () {
    db.photoMeta.upsert(testPhotoMeta('mt1'));
    db.photoMeta.upsert(testPhotoMeta('mt2'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1030', centroid: v(0.1), size: 1));
    // 被标记的 dropId 在用户合并时也必须删净（默认 false）。
    db.faceDao.insertPerson(PersonRow(
        id: 'p1031', centroid: v(0.2), size: 1, userTouched: true));
    db.faceDao.insertFaces([
      FaceRow(id: 'mt1#0', photoId: 'mt1', personId: 'p1030',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'mt1');
    db.faceDao.insertFaces([
      FaceRow(id: 'mt2#0', photoId: 'mt2', personId: 'p1031',
          vec: v(0.6), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'mt2');
    db.faceDao.mergePersons(keepId: 'p1030', dropId: 'p1031',
        markUserTouched: true);
    final persons = db.faceDao.listPersons();
    expect(persons.length, 1);
    expect(persons.single.id, 'p1030');
    expect(persons.single.userTouched, isTrue, reason: '用户合并必须置位');
    expect(db.faceDao.faceById('mt2#0').personId, 'p1030');
    expect(db.faceDao.faceById('mt1#0').personId, 'p1030');

    // 置位失败整体回滚：触发器只在 user_touched=1 写入时抛，
    // 脸已挪、簿记已写之后才炸——脸/簿记/drop 行须全部回滚。
    db.photoMeta.upsert(testPhotoMeta('mt3'));
    db.photoMeta.upsert(testPhotoMeta('mt4'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1032', centroid: v(0.3), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p1033', centroid: v(0.4), size: 1));
    db.faceDao.insertFaces([
      FaceRow(id: 'mt3#0', photoId: 'mt3', personId: 'p1032',
          vec: v(0.7), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'mt3');
    db.faceDao.insertFaces([
      FaceRow(id: 'mt4#0', photoId: 'mt4', personId: 'p1033',
          vec: v(0.8), score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'mt4');
    db.db.execute('CREATE TRIGGER fail_mark BEFORE UPDATE OF user_touched ON person '
        "WHEN NEW.user_touched = 1 BEGIN SELECT RAISE(ABORT, 'forced mark failure'); END");
    expect(() => db.faceDao.mergePersons(keepId: 'p1032', dropId: 'p1033',
        markUserTouched: true), throwsA(anything));
    expect(db.faceDao.faceById('mt4#0').personId, 'p1033',
        reason: '置位失败必须整体回滚，脸不得半途易主');
    expect(db.faceDao.listPersons().map((p) => p.id), containsAll(['p1032', 'p1033']),
        reason: 'drop 行不得在回滚后消失');
  });

  test('insertFaces 事务保证原子替换', () {
    db.photoMeta.upsert(testPhotoMeta('txTest'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0099', name: null, centroid: v(0.1), size: 1));
    // 首次插入 2 条脸
    db.faceDao.insertFaces([
      FaceRow(id: 'txTest#0', photoId: 'txTest', personId: 'p0099',
          vec: v(0.5), score: 0.9, bbox: [0, 0, 100, 100]),
      FaceRow(id: 'txTest#1', photoId: 'txTest', personId: 'p0099',
          vec: v(0.6), score: 0.8, bbox: [0, 0, 100, 100]),
    ], photoId: 'txTest');
    expect(db.faceDao.facesOfPerson('p0099').length, 2);

    // 重新插入 3 条脸（事务：先删旧 2 条，再插新 3 条）
    db.faceDao.insertFaces([
      FaceRow(id: 'txTest#2', photoId: 'txTest', personId: 'p0099',
          vec: v(0.7), score: 0.7, bbox: [0, 0, 100, 100]),
      FaceRow(id: 'txTest#3', photoId: 'txTest', personId: 'p0099',
          vec: v(0.8), score: 0.6, bbox: [0, 0, 100, 100]),
      FaceRow(id: 'txTest#4', photoId: 'txTest', personId: 'p0099',
          vec: v(0.9), score: 0.5, bbox: [0, 0, 100, 100]),
    ], photoId: 'txTest');
    // 验证旧脸已清、新脸已入库
    final faces = db.faceDao.facesOfPerson('p0099');
    expect(faces.length, 3);
    expect(faces.map((f) => f.id), containsAll(['txTest#2', 'txTest#3', 'txTest#4']));
    expect(faces.map((f) => f.id), isNot(contains('txTest#0')));
    expect(faces.map((f) => f.id), isNot(contains('txTest#1')));
  });
}
