/// m11（安全批次 3）：人脸裁片生命周期回归锁。
/// 裁片是派生数据：墓碑（不可复活）清理只删 `<photoId>#<i>.jpg`，
/// 重摄入脸数变少时删掉不再被行引用的旧裁片；照片本体与 face 行语义不变。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/data/face/face_ort_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/pipeline/face_service.dart';

/// 云响应路径不用 client，本地 processPhoto 路径用最小假类。
class _FakeFaceClient extends FaceOrtClient {
  _FakeFaceClient(this.faceCounts);
  final List<int> faceCounts;
  var _calls = 0;

  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final n = faceCounts[_calls++];
    return PhotoFacesResult([
      for (var i = 0; i < n; i++)
        PhotoFace(
          bbox: [10.0 + i, 10.0, 110.0 + i, 110.0],
          score: 0.9,
          vec: Float32List.fromList(List<double>.filled(512, 0.1)),
          alignedJpeg: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
          eyeRatio: 0.5,
        ),
    ]);
  }
}

EnrichFace ef(List<double> vec) => EnrichFace(
      bboxMid: const [10.0, 10.0, 110.0, 110.0],
      score: 0.9,
      vec: vec,
      cropB64: base64Encode(const [0xFF, 0xD8, 0xFF, 0xD9]),
      eyeRatio: 0.5,
    );

void main() {
  late AppDatabase db;
  late Directory tmp;
  late String facesDir;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('facecrop');
    db = AppDatabase.openAt(File('${tmp.path}/t.db'));
    facesDir = '${tmp.path}/faces';
    Directory(facesDir).createSync(recursive: true);
  });
  tearDown(() {
    db.db.close();
    tmp.deleteSync(recursive: true);
  });

  PhotoMeta makePhoto(String id) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'abc$id',
        modality: MediaModality.photo,
      );

  test('m11 deleteCropsFor：只删指定墓碑照片的 <id>#<i>.jpg，其它照片与无关文件原样', () {
    for (final n in ['100#0.jpg', '100#1.jpg', '101#0.jpg', 'notes.txt']) {
      File('$facesDir/$n').writeAsBytesSync(const [1]);
    }
    final n = FaceService.deleteCropsFor(facesDir, {'100'});
    expect(n, 2);
    expect(File('$facesDir/100#0.jpg').existsSync(), isFalse);
    expect(File('$facesDir/100#1.jpg').existsSync(), isFalse);
    expect(File('$facesDir/101#0.jpg').existsSync(), isTrue);
    expect(File('$facesDir/notes.txt').existsSync(), isTrue);
  });

  test('m11 ingestFaces：脸数变少时旧 #k 裁片被删、仍在行的保留', () async {
    db.photoMeta.upsert(makePhoto('c3'));
    final svc = FaceService(db, _FakeFaceClient(const []), facesDir);
    final vec = List<double>.filled(512, 0.1);
    await svc.ingestFaces('c3', [ef(vec), ef(vec)], 1000, 1000);
    expect(File('$facesDir/c3#0.jpg').existsSync(), isTrue);
    expect(File('$facesDir/c3#1.jpg').existsSync(), isTrue);
    await svc.ingestFaces('c3', [ef(vec)], 1000, 1000);
    expect(File('$facesDir/c3#0.jpg').existsSync(), isTrue);
    expect(File('$facesDir/c3#1.jpg').existsSync(), isFalse);
    expect(db.db.select('SELECT COUNT(*) c FROM face WHERE photo_id = ?', ['c3']).first['c'], 1);
  });

  test('m11 processPhoto（本地档）：脸数变少时旧 #k 裁片被删', () async {
    db.photoMeta.upsert(makePhoto('p7'));
    final svc = FaceService(db, _FakeFaceClient([2, 1]), facesDir);
    await svc.processAll();
    expect(File('$facesDir/p7#0.jpg').existsSync(), isTrue);
    expect(File('$facesDir/p7#1.jpg').existsSync(), isTrue);
    // 重摄入（模拟 reface：failed 下轮重试，done 会被 processAll 跳过）
    db.db.execute("UPDATE face_meta SET status = 'failed' WHERE photo_id = ?", ['p7']);
    await svc.processAll();
    expect(db.db.select('SELECT COUNT(*) c FROM face WHERE photo_id = ?', ['p7']).first['c'], 1);
  });

  test('m11 permanentTombstonedIds：用户隐藏墓碑在集合内，外部缺席墓碑不在', () {
    for (final id in ['a', 'b', 'c']) {
      db.photoMeta.upsert(makePhoto(id));
    }
    db.photoMeta.markDeleted(['a']);
    expect(db.photoMeta.hideForever(['a']), 1);
    db.photoMeta.markAbsent({'a', 'c'});
    expect(db.photoMeta.permanentTombstonedIds(), {'a'});
    expect(db.photoMeta.externallyMissingTombstonedIds(), {'b'});
  });
}
