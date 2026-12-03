/// S26（对抗审查，2026-11-10）：name_person 空 person 参数守卫。
///
/// 兄弟工具 find_photos_by_person / remove_photo_from_person 都有空参数
/// 守卫；name_person 缺。空串经 _resolvePerson 的模糊匹配在「库中恰一位
/// 人物」时静默命中，改名直落——绕过多匹配澄清路径。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_people.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('tool_people_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());

    // 库中恰一位人物：空 person 若不守卫，前缀匹配会静默命中它。
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/tmp/p1.jpg',
        sha256: 's-p1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: null, centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([
      FaceRow(
          id: 'f1',
          photoId: 'p1',
          personId: 'p0001',
          vec: Float32List(512),
          score: 0.9,
          bbox: const [0, 0, 10, 10]),
    ], photoId: 'p1');
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<ToolOutcome> name(Map<String, dynamic> args) {
    final def = peopleTools.firstWhere((t) => t.name == 'name_person');
    return def.handler(args, deps);
  }

  test('S26：空 person 参数不改名，回澄清提示', () async {
    final out = await name({'person': '', 'name': '小明'});
    expect(out.text, contains('请说明要命名哪一位人物'));

    final people = db.faceDao.listPersons();
    expect(people.single.name, isNull,
        reason: '空参数不得静默命中唯一人物并改名');
  });

  test('S26 负例：给对参数时改名照常生效（守卫不过度拦）', () async {
    final out = await name({'person': 'p0001', 'name': '小明'});
    expect(out.text, contains('小明'));
    expect(db.faceDao.listPersons().single.name, '小明');
  });

  // R2-6：name_person 库写刷新钩（成功恰 1 次/失败 0 次）。
  test('R2-6：name_person 成功恰 1 次；没找到人物 0 次', () async {
    var bumps = 0;
    ToolDeps recDeps() => ToolDeps(db: db, search: h.noSearch(),
        onLibraryWrite: () => bumps++);
    final def = peopleTools.firstWhere((t) => t.name == 'name_person');
    var out = await def.handler({'person': 'p0001', 'name': '小明'}, recDeps());
    // K2：回执用称呼（p0001 未命名 → 人物1），不再打印 p 编号。
    expect(out.text, contains('已把「人物1」命名为「小明」'));
    expect(out.text, contains('共 1 张照片'));
    expect(out.text, contains('没有撤销按钮'));
    expect(out.text, isNot(contains('p0001')));
    expect(bumps, 1);
    out = await def.handler({'person': '不存在', 'name': 'x'}, recDeps());
    expect(out.text, contains('没找到人物'));
    expect(bumps, 1);
  });

  // R2-8：脸数冒充照片数——展示口径统一=照片数。
  group('R2-8 照片口径', () {
    // 夹具：1 张照片 9 张脸的人物 p0002（person.size 存量写 9=脸数）。
    void seedNineFacesOnePhoto() {
      db.photoMeta.upsert(PhotoMeta(
          id: 'p2',
          path: '/tmp/p2.jpg',
          sha256: 's-p2',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
      db.faceDao.insertPerson(PersonRow(
          id: 'p0002', name: null, centroid: Float32List(512), size: 9));
      db.faceDao.insertFaces([
        for (var i = 0; i < 9; i++)
          FaceRow(
              id: 'f9-$i',
              photoId: 'p2',
              personId: 'p0002',
              vec: Float32List(512),
              score: 0.9,
              bbox: const [0, 0, 10, 10]),
      ], photoId: 'p2');
    }

    test('9 脸 1 照人物：list_people 花名册报「1 张」', () async {
      seedNineFacesOnePhoto();
      final def = peopleTools.firstWhere((t) => t.name == 'list_people');
      final out = await def.handler({}, deps);
      expect(out.text, contains('人物2 | 1 张')); // K2：未命名只打称呼
      expect(out.text, isNot(contains('9 张')));
    });

    test('9 脸 1 照人物：name_person 回执报「共 1 张照片」', () async {
      seedNineFacesOnePhoto();
      final def = peopleTools.firstWhere((t) => t.name == 'name_person');
      final out = await def.handler({'person': 'p0002', 'name': '小明'}, deps);
      expect(out.text, contains('共 1 张照片'));
      expect(out.text, isNot(contains('共 9 张')));
    });

    test('unassign 后 person.size 写活照片脸数（facesOfPerson 口径）', () async {
      // 照片 pa：2 张脸；照片 pb：1 张脸；移出 pb 后剩 pa 的 2 张脸——
      // person.size 应=2（脸数），旧照片数口径会写成 1（两口径在此分叉）。
      db.photoMeta.upsert(PhotoMeta(
          id: 'pa', path: '/tmp/pa.jpg', sha256: 's-pa',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
      db.photoMeta.upsert(PhotoMeta(
          id: 'pb', path: '/tmp/pb.jpg', sha256: 's-pb',
          modality: MediaModality.photo, timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
      db.faceDao.insertPerson(PersonRow(
          id: 'p0003', name: '老王', centroid: Float32List(512), size: 3));
      db.faceDao.insertFaces([
        FaceRow(id: 'fa1', photoId: 'pa', personId: 'p0003',
            vec: Float32List(512), score: 0.9, bbox: const [0, 0, 10, 10]),
        FaceRow(id: 'fa2', photoId: 'pa', personId: 'p0003',
            vec: Float32List(512), score: 0.8, bbox: const [0, 0, 10, 10]),
      ], photoId: 'pa');
      db.faceDao.insertFaces([
        FaceRow(id: 'fb1', photoId: 'pb', personId: 'p0003',
            vec: Float32List(512), score: 0.9, bbox: const [0, 0, 10, 10]),
      ], photoId: 'pb');
      final def = peopleTools.firstWhere(
          (t) => t.name == 'remove_photo_from_person');
      final out = await def.handler({'person': '老王', 'photo_id': 'pb'}, deps);
      expect(out.text, contains('现 1 张')); // 回执展示=照片口径
      expect(out.text, contains('已冻结该人物的自动归类'));
      expect(out.text, contains('后续扫描不会再把这些脸自动分回去'));
      expect(db.faceDao.listPersons().firstWhere((p) => p.id == 'p0003').userTouched,
          isTrue);
      final size = db.faceDao.listPersons().firstWhere((p) => p.id == 'p0003').size;
      expect(size, db.faceDao.facesOfPerson('p0003').length);
      expect(size, 2, reason: 'photo pa 还剩 2 张脸；照片数口径是 1——旧代码会写 1');
    });
  });

  test('S7：merge/split 提案携带双方活成员缩略图 id（软删成员排除）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'p2', path: '/tmp/p2.jpg', sha256: 's-p2',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'p3', path: '/tmp/p3.jpg', sha256: 's-p3',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: '另一人', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([
      FaceRow(id: 'f2', photoId: 'p2', personId: 'p0002',
          vec: Float32List(512), score: 0.9, bbox: const [0, 0, 10, 10]),
    ], photoId: 'p2');
    db.faceDao.insertFaces([
      FaceRow(id: 'f3', photoId: 'p3', personId: 'p0001',
          vec: Float32List(512), score: 0.9, bbox: const [0, 0, 10, 10]),
    ], photoId: 'p3');
    db.photoMeta.upsert(PhotoMeta(
        id: 'p4', path: '/tmp/p4.jpg', sha256: 's-p4',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16), deleted: true));
    db.faceDao.insertFaces([
      FaceRow(id: 'f4', photoId: 'p4', personId: 'p0001',
          vec: Float32List(512), score: 0.9, bbox: const [0, 0, 10, 10]),
    ], photoId: 'p4');

    final mergeDef = peopleTools.firstWhere((t) => t.name == 'merge_persons');
    final merged = (await mergeDef.handler(
        {'person_a': 'p0001', 'person_b': 'p0002'}, deps)).organizeProposal!;
    expect(merged.memberPhotoIds, ['p1', 'p3']);
    expect(merged.dropMemberPhotoIds, ['p2']);

    final splitDef = peopleTools.firstWhere((t) => t.name == 'split_person');
    final split = (await splitDef.handler(
        {'person': 'p0001', 'photo_ids': ['p3']}, deps)).organizeProposal!;
    expect(split.memberPhotoIds, ['p1']);
    expect(split.dropMemberPhotoIds, ['p3']);
    expect(split.summary, contains('多张脸会一并拆出'));
  });

  test('find_photos_by_person 说明用「人物2」，不出现 p0002 编号示例', () {
    final def = peopleTools.firstWhere((t) => t.name == 'find_photos_by_person');
    expect(def.description, contains('人物2'));
    expect(def.description, isNot(matches(RegExp(r'p\d{4}'))));
  });

}
