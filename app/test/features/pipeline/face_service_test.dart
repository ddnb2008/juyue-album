library;

import 'dart:io';
import 'dart:convert';
import 'dart:math' show sqrt;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/data/face/scrfd_decode.dart';
import 'package:juyue_album/data/face/face_ort_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/features/pipeline/face_service.dart';

/// 假客户端：每图 1 张脸；向量按 photoId 决定（同组同向量）。
class FakeFaceClient extends FaceOrtClient {
  FakeFaceClient(this.vecOf, {this.sampledWidth = 1024, this.sampledHeight = 1024, this.kpsOverride, this.eyeRatioOverride = 0.5});
  final String Function(String photoId) vecOf;
  final int sampledWidth;
  final int sampledHeight;
  final List<double>? kpsOverride;
  final double eyeRatioOverride;

  @override
  Future<void> init() async {}

  @override
  Future<DetectResult> detect(String imagePath) async => DetectResult([
        FaceBox(
            x1: 10, y1: 10, x2: 110, y2: 110, score: 0.9,
            kps: kpsOverride ?? _defaultFaceKps(500.0, 500.0)),
      ], sampledWidth, sampledHeight, sampledWidth, sampledHeight);

  /// 标准五点人脸模式（中心在 cx,cy），约 60×80 像素。
  static List<double> _defaultFaceKps(double cx, double cy) => [
    cx - 15, cy - 10, // 左眼
    cx + 15, cy - 10, // 右眼
    cx,      cy,      // 鼻尖
    cx - 10, cy + 20, // 左嘴角
    cx + 10, cy + 20, // 右嘴角
  ];

  Float32List _makeVec(String seed) {
    final v = Float32List(512);
    final offset = seed.isNotEmpty ? seed.codeUnitAt(0) : 0;
    for (var i = 0; i < 512; i++) {
      final sign = ((offset + i) % 2 == 0) ? 1.0 : -1.0;
      v[i] = sign * ((i % 10) + 1) / 10.0;
    }
    var n = 0.0;
    for (final x in v) {
      n += x * x;
    }
    n = sqrt(n);
    return Float32List.fromList([for (final x in v) x / n]);
  }

  @override
  Future<Float32List> embed(String imagePath, List<double> matrix,
      {String? saveAlignedPath}) async {
    final photoId = imagePath.split('/').last.split('.').first;
    return _makeVec(vecOf(photoId));
  }

  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final photoId = imagePath.split('/').last.split('.').first;
    return PhotoFacesResult([
      PhotoFace(
        bbox: [10, 10, 110, 110],
        score: 0.9,
        vec: _makeVec(vecOf(photoId)),
        alignedJpeg: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]), // 假 JPEG
        eyeRatio: eyeRatioOverride,
      ),
    ]);
  }

  @override
  void dispose() {}
}

/// 继承 FakeFaceClient，只在 explodeOn 那张图上炸，其余走假检测。
class _ExplodingDetect extends FakeFaceClient {
  _ExplodingDetect(super.vecOf, {required this.explodeOn});
  final String explodeOn;
  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final photoId = imagePath.split('/').last.split('.').first;
    if (photoId == explodeOn) throw StateError('boom');
    return super.processPhoto(imagePath);
  }
}

/// 全灭客户端：processPhoto 恒抛（#27 全灭跳过收尾分支的判定面）。
class _AlwaysExplode extends FakeFaceClient {
  _AlwaysExplode() : super((_) => 'dummy');
  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async =>
      throw StateError('boom');
}

/// 测试用：junk 图模拟 oob 过滤后无脸（空结果），其余走假检测。
class _AlternatingKps extends FakeFaceClient {
  _AlternatingKps(super.vecOf);
  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final photoId = imagePath.split('/').last.split('.').first;
    // junk: kps 全在 (-500,-500)，oob≈1.0 → 被过滤
    // good: kps 在中心，oob=0 → 保留
    if (photoId == 'junk') {
      return const PhotoFacesResult([]); // 模拟 oob 过滤后无脸
    }
    return super.processPhoto(imagePath);
  }
}

/// 标准 EnrichFace fixture（fake JPEG 裁片；bbox/score/eyeRatio 缺省 =
/// 常规单脸 [10,10,110,110] / 0.9 / 0.5）。
EnrichFace ef(
  List<double> vec, {
  List<double>? bbox,
  double eyeRatio = 0.5,
  double score = 0.9,
}) =>
    EnrichFace(
      bboxMid: bbox ?? const [10.0, 10.0, 110.0, 110.0],
      score: score,
      vec: vec,
      cropB64: base64Encode(const [0xFF, 0xD8, 0xFF, 0xD9]), // 假 JPEG
      eyeRatio: eyeRatio,
    );

/// 多脸客户端：每图返回多张脸，向量由 vecMap 决定。
class _MultiFaceClient extends FakeFaceClient {
  _MultiFaceClient(this.vecMap, {this.eyeRatioMap = const {}})
      : super((_) => 'dummy');
  final Map<String, List<Float32List>> vecMap; // photoId → [vec1, vec2, ...]
  final Map<String, List<double>> eyeRatioMap; // photoId → [er1, er2, ...]

  @override
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final photoId = imagePath.split('/').last.split('.').first;
    final vecs = vecMap[photoId] ?? [];
    final eyeRatios = eyeRatioMap[photoId] ?? List.filled(vecs.length, 0.5);
    return PhotoFacesResult([
      for (var i = 0; i < vecs.length; i++)
        PhotoFace(
          bbox: [10 + i * 100, 10, 110 + i * 100, 110],
          score: 0.9,
          vec: vecs[i],
          alignedJpeg: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
          eyeRatio: eyeRatios[i],
        ),
    ]);
  }
}

void main() {
  late AppDatabase db;
  Directory? tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('facesvc');
    db = AppDatabase.openAt(File('${tmp!.path}/t.db'));
  });
  tearDown(() {
    db.db.close();
    tmp?.deleteSync(recursive: true);
  });

  PhotoMeta makePhoto(String id, {MediaModality modality = MediaModality.photo}) =>
      PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'abc$id',
        modality: modality,
      );

  test('两人各两片 → 两个 person、尺寸正确、face_meta 全 done', () async {
    db.photoMeta.upsert(makePhoto('a1'));
    db.photoMeta.upsert(makePhoto('a2'));
    db.photoMeta.upsert(makePhoto('b1'));
    db.photoMeta.upsert(makePhoto('b2'));
    final svc = FaceService(db, FakeFaceClient((p) => p.substring(0, 1)),
        '${tmp!.path}/faces');
    final n = await svc.processAll();
    expect(n, 4);
    final persons = db.faceDao.listPersons();
    expect(persons.length, 2);
    expect(persons.every((p) => p.size == 2), isTrue);
    expect(db.faceDao.faceMetaIds(), {'a1', 'a2', 'b1', 'b2'});
  });

  test('截图/文档模态与软删照片不进 face 流水', () async {
    db.photoMeta.upsert(makePhoto('shot', modality: MediaModality.screenshot));
    db.photoMeta.upsert(makePhoto('doc', modality: MediaModality.document));
    final deleted = makePhoto('del');
    db.photoMeta.upsert(deleted);
    db.db.execute('UPDATE photo_meta SET deleted = 1 WHERE id = ?', ['del']);
    final svc = FaceService(db, FakeFaceClient((p) => p), '${tmp!.path}/faces');
    expect(await svc.processAll(), 0);
    expect(db.faceDao.faceMetaIds(), isEmpty);
  });

  test('检测抛错的片写 failed 标记不阻断其它', () async {
    db.photoMeta.upsert(makePhoto('bad'));
    db.photoMeta.upsert(makePhoto('good'));
    final svc = FaceService(
        db,
        _ExplodingDetect((p) => p, explodeOn: 'bad'),
        '${tmp!.path}/faces');
    expect(await svc.processAll(), 2);
    final rows = db.db.select('SELECT photo_id, status FROM face_meta');
    final status = {for (final r in rows) r['photo_id']: r['status']};
    expect(status['bad'], 'failed');
    expect(status['good'], 'done');
  });

  test('垃圾 kps（oob > 0.95）被跳过，好脸保留', () async {
    db.photoMeta.upsert(makePhoto('junk'));
    db.photoMeta.upsert(makePhoto('good'));
    final svc = FaceService(
        db, _AlternatingKps((p) => p), '${tmp!.path}/faces');
    expect(await svc.processAll(), 2);
    final faces = db.db.select('SELECT photo_id, id FROM face');
    final photoIds = faces.map((r) => r['photo_id']).toSet();
    expect(photoIds, contains('good'));
    expect(photoIds, isNot(contains('junk')));
    final meta = db.db.select('SELECT photo_id, n_faces FROM face_meta');
    final nFaces = {for (final r in meta) r['photo_id']: r['n_faces']};
    expect(nFaces['junk'], 0);
    expect(nFaces['good'], 1);
  });

  test('v7 聚类：顺序污染+自省修复（354#2/355#1/355#2 同构）', () async {
    // A、B cos 0.38 错配入同簇；C 与 A cos 0.61 但与 B 仅 0.30。
    // assign 后 A、B 同簇且 C 进不来（对 B<0.35）；
    // 收尾自省后 A 与 C 同簇、B 释放。
    // 使用 3D 向量精确控制余弦值。
    final vA = Float32List.fromList([1.0, 0.0, 0.0]);
    final vB = Float32List.fromList([0.38, 0.925, 0.0]); // cos(A,B)=0.38
    final vC = Float32List.fromList([0.61, 0.0, 0.792]); // cos(A,C)=0.61, cos(B,C)≈0.23

    db.photoMeta.upsert(makePhoto('p1')); // A
    db.photoMeta.upsert(makePhoto('p2')); // B
    db.photoMeta.upsert(makePhoto('p3')); // C

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
          'p3': [vC],
        }),
        '${tmp!.path}/faces');
    await svc.processAll();

    final faces = db.faceDao.listAllFaces();
    final personA = faces.firstWhere((f) => f.id.contains('p1')).personId;
    final personB = faces.firstWhere((f) => f.id.contains('p2')).personId;
    final personC = faces.firstWhere((f) => f.id.contains('p3')).personId;

    // 自省后：A 与 C 同簇（cos=0.61），B 释放（与 A cos=0.38 但被 C 抢走）。
    expect(personA, equals(personC));
    expect(personB, isNot(equals(personA)));
  });

  test('v7 聚类：自省严格更优守卫（现簇 min 0.45，外簇 best 0.44 → 不挪）', () async {
    // D 现簇最小值 0.45、最优外簇最小值 0.44，断言 D 不挪。
    final vA = _makeVecFromCos(0);
    final vB = _makeVecFromCos(0.50); // cos(A,B)=0.50
    final vC = _makeVecFromCos(0.40); // cos(A,C)=0.40
    final vD = _makeVecFromCos(0.45); // cos(A,D)=0.45, cos(B,D)=0.45

    db.photoMeta.upsert(makePhoto('p1')); // A
    db.photoMeta.upsert(makePhoto('p2')); // B
    db.photoMeta.upsert(makePhoto('p3')); // C
    db.photoMeta.upsert(makePhoto('p4')); // D

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
          'p3': [vC],
          'p4': [vD],
        }),
        '${tmp!.path}/faces');
    await svc.processAll();

    final faces = db.faceDao.listAllFaces();
    final personA = faces.firstWhere((f) => f.id.contains('p1')).personId;
    final personB = faces.firstWhere((f) => f.id.contains('p2')).personId;
    final personD = faces.firstWhere((f) => f.id.contains('p4')).personId;

    // D 与 A、B 同簇（min cos=0.45），C 单独（cos(A,C)=0.40<0.35 阈值）。
    // D 不挪到 C（cos=0.44<0.45）。
    expect(personA, equals(personB));
    expect(personA, equals(personD));
  });

  test('v7 聚类：自省后不变量（多脸 person 簇内两两 cos ≥ 0.35）', () async {
    final vA = _makeVecFromCos(0);
    final vB = _makeVecFromCos(0.40);
    final vC = _makeVecFromCos(0.50);

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));
    db.photoMeta.upsert(makePhoto('p3'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
          'p3': [vC],
        }),
        '${tmp!.path}/faces');
    await svc.processAll();

    // 验证：每个多脸 person 簇内两两 cos ≥ 0.35。
    final persons = db.faceDao.listPersons();
    for (final p in persons) {
      if (p.size < 2) continue;
      final faces = db.faceDao.facesOfPerson(p.id);
      for (var i = 0; i < faces.length; i++) {
        for (var j = i + 1; j < faces.length; j++) {
          final cos = _cosine(faces[i].vec, faces[j].vec);
          expect(cos, greaterThanOrEqualTo(0.35),
              reason: 'person ${p.id} faces ${faces[i].id} & ${faces[j].id} cos=$cos < 0.35');
        }
      }
    }
  });

  test('展示层过滤：纯侧/背人物不进横滑栏（eye_ratio < 0.22）', () async {
    // 人物甲（成员 eye_ratio 0.40/0.35）与人物乙（成员 0.10/0.05）都真实入库，
    // 断言横滑栏查询含甲不含乙、hasFrontalFace 甲 true 乙 false。
    // 使用 3D 向量确保两簇分离（cos < 0.35）。
    final vA = Float32List.fromList([1.0, 0.0, 0.0]);
    final vB = Float32List.fromList([0.95, 0.31, 0.0]); // cos(A,B)≈0.95
    final vC = Float32List.fromList([0.0, 1.0, 0.0]); // cos(A,C)=0, cos(B,C)=0.31
    final vD = Float32List.fromList([0.1, 0.99, 0.0]); // cos(A,D)=0.1, cos(B,D)≈0.33

    db.photoMeta.upsert(makePhoto('p1')); // 甲脸1
    db.photoMeta.upsert(makePhoto('p2')); // 甲脸2
    db.photoMeta.upsert(makePhoto('p3')); // 乙脸1
    db.photoMeta.upsert(makePhoto('p4')); // 乙脸2

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
          'p3': [vC],
          'p4': [vD],
        }, eyeRatioMap: {
          'p1': [0.40],
          'p2': [0.35],
          'p3': [0.10],
          'p4': [0.05],
        }),
        '${tmp!.path}/faces');
    await svc.processAll();

    final persons = db.faceDao.listPersons();
    expect(persons.length, greaterThanOrEqualTo(2));

    // 找到甲、乙的 person_id。
    final faces = db.faceDao.listAllFaces();
    final personA = faces.firstWhere((f) => f.id.contains('p1')).personId;
    final personB = faces.firstWhere((f) => f.id.contains('p3')).personId;

    expect(db.faceDao.hasFrontalFace(personA), isTrue);
    expect(db.faceDao.hasFrontalFace(personB), isFalse);
  });

  test('eye_ratio 落库：processPhoto 返回的 eyeRatio 逐行写进 face 表', () async {
    final vA = _makeVecFromCos(0);
    db.photoMeta.upsert(makePhoto('p1'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
        }, eyeRatioMap: {
          'p1': [0.37],
        }),
        '${tmp!.path}/faces');
    await svc.processAll();

    final faces = db.faceDao.listAllFaces();
    expect(faces.length, 1);
    expect(faces.first.eyeRatio, closeTo(0.37, 1e-6));
  });

  test('ingestFaces: 2 faces → DB rows + 2048-byte blob + crop file written', () async {
    db.photoMeta.upsert(makePhoto('p1'));
    final svc = FaceService(
        db, FakeFaceClient((p) => p), '${tmp!.path}/faces');
    
    // Create 2 EnrichFace objects with 512-dim vectors
    final vec1 = List<double>.filled(512, 0.1);
    final vec2 = List<double>.filled(512, 0.2);
    final faces = [
      ef(vec1, bbox: [100.0, 100.0, 200.0, 200.0]),
      ef(vec2, bbox: [300.0, 300.0, 400.0, 400.0], score: 0.8, eyeRatio: 0.6),
    ];

    await svc.ingestFaces('p1', faces, 1000, 1000);
    
    // Verify 2 face rows inserted
    final faceRows = db.db.select('SELECT * FROM face WHERE photo_id = ?', ['p1']);
    expect(faceRows.length, 2);
    
    // Verify vec is 2048 bytes (512 × 4 bytes)
    final vecBlob = faceRows.first['vec'] as Uint8List;
    expect(vecBlob.length, 2048);
    
    // Verify crop files written
    expect(File('${tmp!.path}/faces/p1#0.jpg').existsSync(), isTrue);
    expect(File('${tmp!.path}/faces/p1#1.jpg').existsSync(), isTrue);
    
    // Verify face_meta done with n_faces=2
    final meta = db.db.select('SELECT * FROM face_meta WHERE photo_id = ?', ['p1']).first;
    expect(meta['status'], 'done');
    expect(meta['n_faces'], 2);
  });

  test('ingestFaces: empty faces list → face_meta done with n_faces=0', () async {
    db.photoMeta.upsert(makePhoto('p2'));
    final svc = FaceService(
        db, FakeFaceClient((p) => p), '${tmp!.path}/faces');
    
    await svc.ingestFaces('p2', [], 1000, 1000);
    
    // Verify face_meta done with n_faces=0
    final meta = db.db.select('SELECT * FROM face_meta WHERE photo_id = ?', ['p2']).first;
    expect(meta['status'], 'done');
    expect(meta['n_faces'], 0);
    
    // Verify no face rows
    final faceRows = db.db.select('SELECT * FROM face WHERE photo_id = ?', ['p2']);
    expect(faceRows.length, 0);
  });

  test('ingestFaces: idempotent (delete-then-insert)', () async {
    db.photoMeta.upsert(makePhoto('p3'));
    final svc = FaceService(
        db, FakeFaceClient((p) => p), '${tmp!.path}/faces');
    
    final vec1 = List<double>.filled(512, 0.1);
    final faces1 = [
      ef(vec1, bbox: [100.0, 100.0, 200.0, 200.0]),
    ];
    
    await svc.ingestFaces('p3', faces1, 1000, 1000);
    expect(db.db.select('SELECT COUNT(*) c FROM face WHERE photo_id = ?', ['p3']).first['c'], 1);
    
    // Call again with different face
    final vec2 = List<double>.filled(512, 0.2);
    final faces2 = [
      ef(vec2, bbox: [300.0, 300.0, 400.0, 400.0], score: 0.8, eyeRatio: 0.6),
    ];
    
    await svc.ingestFaces('p3', faces2, 1000, 1000);
    
    // Verify old face deleted, new face inserted (idempotent)
    final faceRows = db.db.select('SELECT * FROM face WHERE photo_id = ?', ['p3']);
    expect(faceRows.length, 1);
    final bbox = faceRows.first['x1'] as double;
    expect(bbox, 300.0); // new face bbox
  });

  // ═══════════════════════════════════════════════════════════════════
  // Task 2: centroid-based clustering tests (2026-10-21)
  // ═══════════════════════════════════════════════════════════════════

  /// Pad a 3-dim vector to 512 dims (rest zeros, then normalize).
  Float32List pad3to512(List<double> v3) {
    final v = Float32List(512);
    v[0] = v3[0]; v[1] = v3[1]; v[2] = v3[2];
    var n = 0.0;
    for (final x in v) {
      n += x * x;
    }
    n = sqrt(n);
    if (n <= 0) return v;
    return Float32List.fromList([for (final x in v) x / n]);
  }

  test('centroid merge: two clusters at cos 0.994 → merge into one person', () async {
    // Two clusters with centroids at cos 0.994 (above 0.65 threshold)
    // After ingestFaces twice, should merge into one person
    final vA1 = pad3to512([1.0, 0.0, 0.0]);
    final vA2 = pad3to512([0.99, 0.141, 0.0]); // cos(A1,A2)≈0.99
    final vB1 = pad3to512([0.994, 0.109, 0.0]); // cos(A1,B1)≈0.994
    final vB2 = pad3to512([0.985, 0.172, 0.0]); // cos(B1,B2)≈0.985, cos(A1,B2)≈0.985

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA1, vA2],
          'p2': [vB1, vB2],
        }),
        '${tmp!.path}/faces');
    await svc.ingestFaces('p1', [
      ef(vA1),
      ef(vA2, bbox: [120, 10, 220, 110]),
    ], 1000, 1000);
    await svc.ingestFaces('p2', [
      ef(vB1),
      ef(vB2, bbox: [120, 10, 220, 110]),
    ], 1000, 1000);
    // 合并不再随 ingestFaces 尾隐式触发（L5 批末调度），显式跑一次。
    svc.runCentroidMergePass();

    final persons = db.faceDao.listPersons();
    expect(persons.length, 1, reason: 'two clusters at cos 0.994 should merge');
    expect(persons.first.size, 4, reason: 'all 4 faces in one person');
  });

  test('centroid merge: two clusters at cos 0.35 → no merge', () async {
    // Two clusters with centroids at cos 0.35 (below 0.65 threshold)
    // Should remain as two separate persons
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.35, 0.937, 0.0]); // cos(A,B)=0.35

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
        }),
        '${tmp!.path}/faces');
    await svc.ingestFaces('p1', [
      ef(vA),
    ], 1000, 1000);
    await svc.ingestFaces('p2', [
      ef(vB),
    ], 1000, 1000);

    final persons = db.faceDao.listPersons();
    expect(persons.length, 2, reason: 'two clusters at cos 0.35 should not merge');
  });

  test('centroid merge: chain AB 0.9 / BC 0.5 → only AB merges', () async {
    // A-B at 0.9 (merge), B-C at 0.5 (no merge), A-C at ~0.45 (no merge)
    // Result: A+B in one person, C separate
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.9, 0.436, 0.0]); // cos(A,B)=0.9
    final vC = pad3to512([0.45, 0.0, 0.893]); // cos(A,C)=0.45, cos(B,C)≈0.405

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));
    db.photoMeta.upsert(makePhoto('p3'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vA],
          'p2': [vB],
          'p3': [vC],
        }),
        '${tmp!.path}/faces');
    await svc.ingestFaces('p1', [
      ef(vA),
    ], 1000, 1000);
    await svc.ingestFaces('p2', [
      ef(vB),
    ], 1000, 1000);
    await svc.ingestFaces('p3', [
      ef(vC),
    ], 1000, 1000);
    // 最后一次 ingest 后显式跑一次合并通道（原尾调用已移除）。
    svc.runCentroidMergePass();

    final faces = db.faceDao.listAllFaces();
    final personA = faces.firstWhere((f) => f.id.contains('p1')).personId;
    final personB = faces.firstWhere((f) => f.id.contains('p2')).personId;
    final personC = faces.firstWhere((f) => f.id.contains('p3')).personId;

    expect(personA, equals(personB), reason: 'A and B should merge (cos 0.9)');
    expect(personC, isNot(equals(personA)), reason: 'C should not merge with A+B');
    final persons = db.faceDao.listPersons();
    expect(persons.length, 2, reason: 'two persons after merge');
  });

  test('centroid assign: face at cos 0.62 joins, face at 0.58 founds new', () async {
    // Existing person with centroid at [1,0,0]
    // New face at cos 0.62 (above 0.60 threshold) → joins
    // New face at cos < 0.60 to updated centroid → new person
    final vBase = pad3to512([1.0, 0.0, 0.0]);
    final vJoin = pad3to512([0.62, 0.785, 0.0]); // cos=0.62
    // After vJoin joins, centroid ≈ [0.9, 0.436, 0]
    // vNew orthogonal to both vBase and vJoin → cos to centroid < 0.60
    final vNew = pad3to512([0.0, 0.0, 1.0]); // cos to centroid ≈ 0

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));
    db.photoMeta.upsert(makePhoto('p3'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vBase],
          'p2': [vJoin],
          'p3': [vNew],
        }),
        '${tmp!.path}/faces');
    await svc.ingestFaces('p1', [
      ef(vBase),
    ], 1000, 1000);
    await svc.ingestFaces('p2', [
      ef(vJoin),
    ], 1000, 1000);
    await svc.ingestFaces('p3', [
      ef(vNew),
    ], 1000, 1000);

    final faces = db.faceDao.listAllFaces();
    final personBase = faces.firstWhere((f) => f.id.contains('p1')).personId;
    final personJoin = faces.firstWhere((f) => f.id.contains('p2')).personId;
    final personNew = faces.firstWhere((f) => f.id.contains('p3')).personId;

    expect(personBase, equals(personJoin), reason: 'face at cos 0.62 should join');
    expect(personNew, isNot(equals(personBase)), reason: 'face orthogonal to centroid should found new person');
    final persons = db.faceDao.listPersons();
    expect(persons.length, 2, reason: 'two persons after assignment');
  });

  test('centroid merge determinism: equal-size clusters → same survivor ID both runs', () async {
    // Two equal-size clusters at cos 0.70 (above 0.65 threshold)
    // Run twice from scratch, assert same person ID survives
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.70, 0.714, 0.0]); // cos=0.70

    // 两轮独立建库（run1/run2），survivor 取自各自 fresh DB
    final survivors = <String?>[];
    for (final run in ['run1', 'run2']) {
      final tmpDb = AppDatabase.openAt(File('${tmp!.path}/$run.db'));
      tmpDb.photoMeta.upsert(makePhoto('p1'));
      tmpDb.photoMeta.upsert(makePhoto('p2'));
      final svc = FaceService(
          tmpDb,
          _MultiFaceClient({
            'p1': [vA],
            'p2': [vB],
          }),
          '${tmp!.path}/faces$run');
      await svc.ingestFaces('p1', [
        ef(vA),
      ], 1000, 1000);
      await svc.ingestFaces('p2', [
        ef(vB),
      ], 1000, 1000);
      svc.runCentroidMergePass();
      survivors.add(tmpDb.faceDao.listPersons().single.id);
      tmpDb.db.close();
    }

    expect(survivors[0], equals(survivors[1]), reason: 'deterministic merge: same survivor ID');
  });

  test('ingestFaces end-to-end: two near faces + far cluster → correct person count', () async {
    // Photo with two near faces (cos 0.9) + existing far cluster
    // After ingestFaces: person count correct, no empty person rows, near faces share person
    final vFar = pad3to512([1.0, 0.0, 0.0]);
    final vNear1 = pad3to512([0.0, 1.0, 0.0]); // cos(vFar,vNear1)=0
    final vNear2 = pad3to512([0.1, 0.995, 0.0]); // cos(vNear1,vNear2)≈0.995

    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));

    final svc = FaceService(
        db,
        _MultiFaceClient({
          'p1': [vFar],
          'p2': [vNear1, vNear2],
        }),
        '${tmp!.path}/faces');
    await svc.ingestFaces('p1', [
      ef(vFar),
    ], 1000, 1000);
    await svc.ingestFaces('p2', [
      ef(vNear1),
      ef(vNear2, bbox: [120, 10, 220, 110]),
    ], 1000, 1000);
    svc.runCentroidMergePass();

    final persons = db.faceDao.listPersons();
    expect(persons.length, 2, reason: 'two persons: far cluster + near pair');
    expect(persons.every((p) => p.size > 0), isTrue, reason: 'no empty person rows');

    final faces = db.faceDao.listAllFaces();
    final personNear1 = faces.firstWhere((f) => f.id.contains('p2') && f.id.endsWith('#0')).personId;
    final personNear2 = faces.firstWhere((f) => f.id.contains('p2') && f.id.endsWith('#1')).personId;
    expect(personNear1, equals(personNear2), reason: 'two near faces share person');
  });

  // ═══════════════════════════════════════════════════════════════════
  // Task 5: Cover selection quality-weighted (2026-10-22)
  // ═══════════════════════════════════════════════════════════════════

  test('cover selection prefers smaller sharp frontal over bigger blurry', () {
    // Two faces with identical vectors (merge into same person):
    // mc1#0: score=0.5, eye_ratio=0.10, area=10000 → quality=500
    // mc2#0: score=0.95, eye_ratio=0.30, area=2500 → quality=712.5
    // Quality formula: score * eye_ratio * area
    // mc2#0 has higher quality (712.5 > 500) but smaller area (2500 < 10000)
    // With quality formula, mc2#0 should be cover; with area-only, mc1#0 wins.
    db.photoMeta.upsert(makePhoto('mc1'));
    db.photoMeta.upsert(makePhoto('mc2'));
    final v = pad3to512([1.0, 0.0, 0.0]);
    final svc = FaceService(
        db,
        _MultiFaceClient({'mc1': [v], 'mc2': [v]}),
        '${tmp!.path}/faces');
    // mc1 first (low quality: 0.5*0.10*10000=500)
    svc.ingestFaces('mc1', [
      ef(v, bbox: [0, 0, 100, 100], score: 0.5, eyeRatio: 0.10),
    ], 1000, 1000);
    // mc2 second (high quality: 0.95*0.30*2500=712.5)
    svc.ingestFaces('mc2', [
      ef(v, bbox: [0, 0, 50, 50], score: 0.95, eyeRatio: 0.30),
    ], 1000, 1000);
    // Both merge into same person; cover should be mc2#0 (quality=712.5 > 500)
    final persons = db.faceDao.listPersons();
    expect(persons.length, 1);
    expect(persons.first.coverFaceId, 'mc2#0');
  });

  test('donePhotoIds 口径：done 算完成、failed 不算（要重试）', () {
    expect(db.faceDao.donePhotoIds(), isEmpty);
    db.faceDao.upsertMeta(FaceMetaRow(photoId: 'pDone', status: 'done', nFaces: 1));
    db.faceDao.upsertMeta(FaceMetaRow(photoId: 'pFail', status: 'failed', nFaces: 0));
    expect(db.faceDao.donePhotoIds(), {'pDone'});
    expect(db.faceDao.donePhotoIds().contains('pFail'), isFalse);
    // 旧口径对照：faceMetaIds 不过滤 status（其它调用方仍依赖该语义）。
    expect(db.faceDao.faceMetaIds(), {'pDone', 'pFail'});
  });

  test('ingestFaces 逐脸全灭 → face_meta failed（非 done）', () async {
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    // 两张脸 vec 维度都 != 512 → 走真实跳过路径（无测试钩子），全灭。
    await svc.ingestFaces('pAll', [
      ef(Float32List(511)),
      ef(Float32List(100)),
    ], 100, 100);
    final r = db.db
        .select("SELECT status, n_faces FROM face_meta WHERE photo_id = 'pAll'")
        .first;
    expect(r['status'], 'failed');
    expect(r['n_faces'], 0);
    expect(db.db.select("SELECT COUNT(*) c FROM face WHERE photo_id='pAll'").first['c'], 0);
  });

  test('ingestFaces 合法 vec 镜像例 → face_meta done（判别性对照）', () async {
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('pOk', [
      ef(Float32List.fromList(List.filled(512, 0.5))),
    ], 100, 100);
    final r = db.db
        .select("SELECT status, n_faces FROM face_meta WHERE photo_id = 'pOk'")
        .first;
    expect(r['status'], 'done');
    expect(r['n_faces'], 1);
  });

  test('processAll 重试 failed 照片（donePhotoIds 口径）', () async {
    db.photoMeta.upsert(makePhoto('bad'));
    final svc1 = FaceService(
        db, _ExplodingDetect((p) => p, explodeOn: 'bad'), '${tmp!.path}/faces');
    await svc1.processAll();
    expect(
        db.db.select("SELECT status FROM face_meta WHERE photo_id='bad'").first['status'],
        'failed');
    // 换好客户端重跑：failed 不再被跳过 → 真正重处理并翻成 done。
    final svc2 = FaceService(db, FakeFaceClient((p) => p), '${tmp!.path}/faces');
    expect(await svc2.processAll(), 1);
    expect(
        db.db.select("SELECT status FROM face_meta WHERE photo_id='bad'").first['status'],
        'done');
    expect(db.faceDao.faceMetaIds(), {'bad'});
  });

  // #27：全灭轮口径——返回值=尝试数（非成功数，doc 注释显式化），
  // 逐张全 failed，跳过收尾自省且不抛。
  test('processAll 全灭：返回尝试数、face_meta 全 failed、不抛', () async {
    db.photoMeta.upsert(makePhoto('x1'));
    db.photoMeta.upsert(makePhoto('x2'));
    final svc = FaceService(db, _AlwaysExplode(), '${tmp!.path}/faces');
    final n = await svc.processAll();
    expect(n, 2, reason: '口径=尝试数（含失败张），勿当成功数读');
    final rows = db.db.select('SELECT status FROM face_meta');
    expect({for (final r in rows) r['status'] as String}, {'failed'});
    expect(db.faceDao.listAllFaces(), isEmpty);
  });

  // ═══════════════════════════════════════════════════════════════════
  // Wave1 T2：#2 悬空封面 / #6 _load 崩溃 / #18 re-ingest 一致性
  // ═══════════════════════════════════════════════════════════════════

  test('B#2/#18 re-ingest 全灭 → person size/cover/centroid 与 face 表一致', () async {
    db.photoMeta.upsert(makePhoto('pRe'));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    final v = pad3to512([1.0, 0.0, 0.0]);
    await svc.ingestFaces('pRe', [
      ef(v),
      ef(v, bbox: [200, 200, 400, 400], score: 0.95, eyeRatio: 0.8),
    ], 1000, 1000);
    final before = db.faceDao.listPersons();
    expect(before, isNotEmpty);
    expect(before.any((p) => p.coverFaceId?.startsWith('pRe#') ?? false), isTrue);

    // 同片重摄入：两脸维度全错 → rows 空，旧 face 行整批删除
    await svc.ingestFaces('pRe', [ef(Float32List(511)), ef(Float32List(511))], 1000, 1000);

    final faces = db.db.select('SELECT id, person_id FROM face');
    final faceIds = {for (final r in faces) r['id'] as String};
    final persons = db.faceDao.listPersons();
    // 全局不变量：cover 必指向现存、属于本人且未软删的脸
    for (final p in persons) {
      if (p.coverFaceId == null) continue;
      expect(faceIds, contains(p.coverFaceId), reason: '封面不得悬空');
      final owner = faces
          .where((r) => r['id'] == p.coverFaceId)
          .map((r) => r['person_id'] as String)
          .single;
      expect(owner, p.id, reason: '封面不得指向已易主的脸');
    }
    // 幸存者 size 必须等于本人活脸数，centroid 与活脸集合一致
    for (final p in persons) {
      final n = db.db.select(
          'SELECT COUNT(*) c FROM face f JOIN photo_meta pm ON f.photo_id=pm.id '
          'WHERE f.person_id = ? AND pm.deleted = 0', [p.id]).first['c'] as int;
      expect(p.size, n);
      if (n == 0) {
        expect(p.centroid.length, 0, reason: '空人物不得残留旧 512 维质心');
      }
    }
    // 计划字面要求空人物 size=0/cover=NULL；本实现删除无名空壳、保留具名空壳。
    expect(persons, isEmpty, reason: '全灭重摄入后不得留无名空壳污染取号');
    expect(db.db.select('SELECT id FROM person WHERE cover_face_id IS NOT NULL'),
        isEmpty);
    expect(faces, isEmpty);
  });

  test('B#2 cover 易主路径：脸被挪走后重摄入不残留悬空封面', () async {
    db.photoMeta.upsert(makePhoto('pX'));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    final v = pad3to512([1.0, 0.0, 0.0]);
    await svc.ingestFaces('pX', [ef(v)], 1000, 1000);
    expect(db.faceDao.listPersons().single.coverFaceId, 'pX#0');
    // 用户把这张脸移出该人物（tool_impl_people / member_grid_sheet 同款写法）
    db.faceDao.insertPerson(PersonRow(
        id: '__unassigned__', name: null, centroid: Float32List(512), size: 0));
    db.faceDao.moveFaceToPerson('pX#0', '__unassigned__');

    // 全灭重摄入：旧脸行被删，原 person 已不在该脸的 person_id 上
    await svc.ingestFaces('pX', [ef(Float32List(511))], 1000, 1000);
    final rows = db.db.select('SELECT id, cover_face_id FROM person');
    final faceIds = {
      for (final r in db.db.select('SELECT id FROM face')) r['id'] as String
    };
    for (final r in rows) {
      final cover = r['cover_face_id'] as String?;
      expect(cover == null || faceIds.contains(cover), isTrue,
          reason: '封面不得指向已删脸');
    }
    expect(db.db.select('SELECT id FROM face'), isEmpty);
  });

  test('具名人物全灭重摄入后重试 → 用户命名仍挂在幸存脸上', () async {
    db.photoMeta.upsert(makePhoto('pNamed'));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    final v = pad3to512([1.0, 0.0, 0.0]);
    await svc.ingestFaces('pNamed', [ef(v)], 1000, 1000);
    final pid = db.faceDao.listPersons().single.id;
    db.faceDao.setPersonName(pid, '妈妈');

    await svc.ingestFaces('pNamed', [ef(Float32List(511))], 1000, 1000);
    final shell = db.faceDao.listPersons().single;
    expect(shell.name, '妈妈', reason: '全灭重摄入不得抹掉用户命名');
    expect(shell.size, 0);
    expect(shell.coverFaceId, isNull);
    expect(shell.centroid.length, 512,
        reason: '具名空人物必须保留历史质心，重试才有身份证据');

    // 下轮重试成功：脸必须回到原具名人物，不能另起 p0002
    await svc.ingestFaces('pNamed', [ef(v)], 1000, 1000);
    final named = db.faceDao.listPersons().where((p) => p.name == '妈妈').toList();
    expect(named.length, 1);
    final face = db.faceDao.listAllFaces().single;
    expect(face.personId, named.single.id);
    expect(named.single.coverFaceId, face.id);
    expect(named.single.size, 1);
  });

  test('B#6 _load 悬空封面守卫：不经过展示层也能正常摄入', () async {
    db.photoMeta.upsert(makePhoto('corrupt1'));
    db.photoMeta.upsert(makePhoto('corrupt2'));
    db.photoMeta.upsert(makePhoto('next'));
    final v = pad3to512([1.0, 0.0, 0.0]);
    for (final id in ['corrupt1', 'corrupt2']) {
      db.faceDao.insertFaces([
        FaceRow(
            id: '$id#0', photoId: id, personId: 'pBad', vec: v,
            score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.5),
      ], photoId: id);
    }
    // 旧版本损坏库：person 有两个活脸，封面却指向不存在的脸
    db.faceDao.insertPerson(PersonRow(
        id: 'pBad', name: null, centroid: v, size: 2,
        coverFaceId: 'gone#0'));

    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('next', [ef(v)], 1000, 1000);
    expect(db.db
        .select("SELECT status FROM face_meta WHERE photo_id='next'")
        .first['status'], 'done');
    expect(db.db
        .select("SELECT COUNT(*) c FROM face WHERE photo_id='next'")
        .first['c'], 1);
    final cover = db.db
        .select("SELECT cover_face_id FROM person WHERE id='pBad'")
        .first['cover_face_id'] as String?;
    expect(cover, isNot('gone#0'));
    if (cover != null) {
      expect(db.db.select('SELECT id FROM face WHERE id = ?', [cover]), isNotEmpty);
    }
  });

  test('B#6 展示层数据源自愈：≥2 张活照片的损坏人物不再给出悬空封面', () async {
    for (final id in ['old1', 'old2', 'fresh']) {
      db.photoMeta.upsert(makePhoto(id));
    }
    final v = pad3to512([1.0, 0.0, 0.0]);
    db.faceDao.insertPerson(PersonRow(
        id: 'pCorrupt001', name: '旧人物', centroid: v, size: 2,
        coverFaceId: 'gone#0'));
    for (final id in ['old1', 'old2']) {
      db.faceDao.insertFaces([
        FaceRow(
            id: '$id#0', photoId: id, personId: 'pCorrupt001', vec: v,
            score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.5),
      ], photoId: id);
    }
    db.db.execute('UPDATE person SET cover_face_id = ? WHERE id = ?',
        ['gone#0', 'pCorrupt001']);

    // loadPersonCards 的唯一数据源；其 faceById(cover).first 遇悬空即抛
    final cards = db.faceDao.displayPersons();
    expect(cards.map((p) => p.id), contains('pCorrupt001'));
    final cover = cards.firstWhere((p) => p.id == 'pCorrupt001').coverFaceId;
    expect(cover, isNot('gone#0'));
    expect(db.db.select('SELECT id FROM face WHERE id = ?', [cover]), isNotEmpty,
        reason: '自愈后封面必须是现存脸');
    expect(db.db
        .select('SELECT cover_face_id FROM person WHERE id = ?', ['pCorrupt001'])
        .first['cover_face_id'], cover, reason: '自愈须持久化');

    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('fresh', [ef(v)], 1000, 1000);
    expect(db.db
        .select("SELECT status FROM face_meta WHERE photo_id='fresh'")
        .first['status'], 'done');
  });

  test('质心合并回归锁：全零质量脸不擦掉有效封面', () async {
    for (final id in ['z1', 'z2', 'z3']) {
      db.photoMeta.upsert(makePhoto(id));
    }
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.9, 0.436, 0.0]); // cos(vA,vB)≈0.9 > 0.65
    for (final (id, vec) in [('z1', vA), ('z2', vB)]) {
      db.faceDao.insertFaces([
        FaceRow(
            id: '$id#0', photoId: id, personId: 'p$id', vec: vec,
            score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.0),
      ], photoId: id);
    }
    db.faceDao.insertPerson(PersonRow(
        id: 'pz1', name: null, centroid: vA, size: 1, coverFaceId: 'z1#0'));
    db.faceDao.insertPerson(PersonRow(
        id: 'pz2', name: null, centroid: vB, size: 1, coverFaceId: 'z2#0'));

    final svc = FaceService(db, null, '${tmp!.path}/faces');
    // 合并通道改为显式批末调度，不再挂在空脸 ingest 尾部。
    svc.runCentroidMergePass();
    // 直接 SELECT，避开 listPersons() 的读时自愈（否则清封面会被掩盖）。
    final survivor = db.db.select(
        'SELECT id, cover_face_id FROM person').single;
    expect(survivor['id'], 'pz1', reason: '等大簇字典序小的 id 存活');
    expect(survivor['cover_face_id'], 'z1#0',
        reason: '零质量脸不得替换有效封面，也不得清空');
  });

  test('具名空人物不得凭名字抢脸：陌生脸另起无名人物', () async {
    db.photoMeta.upsert(makePhoto('nA'));
    db.photoMeta.upsert(makePhoto('nB'));
    db.photoMeta.upsert(makePhoto('nC'));
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.0, 1.0, 0.0]);
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('nA', [ef(vA)], 1000, 1000);
    await svc.ingestFaces('nB', [ef(vB)], 1000, 1000);
    // 两个具名人物全灭重摄入；历史质心必须保留用于身份判别。
    final ids = db.db.select('SELECT id FROM person ORDER BY id');
    expect(ids.length, 2);
    db.faceDao.setPersonName(ids[0]['id'] as String, '甲');
    db.faceDao.setPersonName(ids[1]['id'] as String, '乙');
    await svc.ingestFaces('nA', [ef(Float32List(511))], 1000, 1000);
    await svc.ingestFaces('nB', [ef(Float32List(511))], 1000, 1000);
    expect(db.db.select('SELECT name FROM person').length, 2);

    // B 的脸重试成功：只能回到乙，不能挂到甲，也不能另起无名人物。
    await svc.ingestFaces('nB', [ef(vB)], 1000, 1000);
    final face = db.faceDao.listAllFaces().single;
    final owner = db.db.select(
        'SELECT name FROM person WHERE id = ?', [face.personId]).single;
    expect(owner['name'], '乙', reason: '正交脸必须按历史质心归位到原名');
    expect(db.db.select('SELECT COUNT(*) c FROM person').first['c'] as int, 2);

    // 完全无关的 C 脸：无具名空壳能凭相似度认领 → 另起无名人物。
    await svc.ingestFaces('nC', [ef(pad3to512([0.0, 0.0, 1.0]))], 1000, 1000);
    final cOwner = db.db.select(
        'SELECT name FROM person p JOIN face f ON f.person_id = p.id '
        "WHERE f.photo_id = 'nC'").single;
    expect(cOwner['name'], isNull, reason: '陌生脸不得写进任何用户名下');
  });

  test('全灭重摄入三轮不留无名空壳、取号不虚涨', () async {
    db.photoMeta.upsert(makePhoto('cyc'));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    final v = pad3to512([1.0, 0.0, 0.0]);
    for (var i = 0; i < 3; i++) {
      await svc.ingestFaces('cyc', [ef(v)], 1000, 1000);
      await svc.ingestFaces('cyc', [ef(Float32List(511))], 1000, 1000);
      expect(db.db.select('SELECT id, name, size FROM person'), isEmpty,
          reason: '每轮无名空壳必须同事务清掉');
    }
    expect(db.faceDao.nextPersonNumber(), 1);
  });

  test('受影响人物重算：旁路人物簿记不受同片重摄入改写', () async {
    db.photoMeta.upsert(makePhoto('touched'));
    db.photoMeta.upsert(makePhoto('bystander'));
    final v = pad3to512([1.0, 0.0, 0.0]);
    // 正交向量：两簇不会被收尾质心并簇改写。
    final vB = pad3to512([0.0, 1.0, 0.0]);
    db.faceDao.insertPerson(PersonRow(
        id: 'pB', name: null, centroid: vB, size: 1,
        coverFaceId: 'bystander#0'));
    db.faceDao.insertFaces([
      FaceRow(id: 'bystander#0', photoId: 'bystander', personId: 'pB',
          vec: vB, score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.5),
    ], photoId: 'bystander');
    // 种完数据后才制造「旁路人物簿记陈旧」：若发生全表重算，三者都会变。
    db.db.execute(
        'UPDATE person SET size = 7, centroid = ?, cover_face_id = ? WHERE id = ?',
        [Uint8List(2048), 'bystander#0', 'pB']);
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('touched', [ef(v)], 1000, 1000);
    await svc.ingestFaces('touched', [ef(Float32List(511))], 1000, 1000);
    final bystander = db.db.select(
        "SELECT size, length(centroid) bytes, cover_face_id FROM person WHERE id = 'pB'").single;
    expect(bystander['size'], 7, reason: '非受影响人物不得被全表重算覆盖');
    expect(bystander['bytes'], 2048);
    expect(bystander['cover_face_id'], 'bystander#0');
    expect(db.db.select("SELECT id FROM person WHERE id != 'pB'"), isEmpty,
        reason: '重摄入产生的无名空壳须清掉');
  });

  test('#55 质心合并：具名人物优先存活，用户命名不因合并丢失', () async {
    // 两个 person：p9001 具名（1 脸），p9002 未名（3 脸，正交分量互成
    // 120° 使其质心恰为 [1,0,…]）。两者质心 cos=1.0 ≥ 0.65 → 必触发
    // 合并。修复前：按大簇存活规则 p9002 吞并 p9001，用户命名被静默
    // 删除且 find_photos_by_person 按名寻址从此失效。
    db.photoMeta.upsert(makePhoto('p1'));
    db.photoMeta.upsert(makePhoto('p2'));
    db.photoMeta.upsert(makePhoto('p3'));
    db.photoMeta.upsert(makePhoto('p4'));

    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB1 = pad3to512([0.599, 0.8, 0.0]);
    final vB2 = pad3to512([0.599, -0.4, 0.6928]);
    final vB3 = pad3to512([0.599, -0.4, -0.6928]);

    db.faceDao.insertPerson(PersonRow(
        id: 'p9001',
        name: '小明',
        centroid: vA,
        size: 1,
        coverFaceId: 'p1#0'));
    db.faceDao.insertPerson(PersonRow(
        id: 'p9002',
        // 三成员正交分量互抵，质心 = [1,0,…]
        centroid: vA,
        size: 3,
        coverFaceId: 'p2#0'));
    db.faceDao.insertFaces([
      FaceRow(id: 'p1#0', photoId: 'p1', personId: 'p9001',
          vec: vA, score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'p1');
    db.faceDao.insertFaces([
      FaceRow(id: 'p2#0', photoId: 'p2', personId: 'p9002',
          vec: vB1, score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'p2');
    db.faceDao.insertFaces([
      FaceRow(id: 'p3#0', photoId: 'p3', personId: 'p9002',
          vec: vB2, score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'p3');
    db.faceDao.insertFaces([
      FaceRow(id: 'p4#0', photoId: 'p4', personId: 'p9002',
          vec: vB3, score: 0.9, bbox: [0, 0, 100, 100]),
    ], photoId: 'p4');

    // 合并通道已挪到批末调度，显式调用；不再靠空脸 ingest 隐式触发。
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    svc.runCentroidMergePass();

    final persons = db.faceDao.listPersons();
    expect(persons.length, 1, reason: '质心 cos=1.0 ≥ 0.65 必合并');
    expect(persons.first.id, 'p9001', reason: '具名人物优先存活（#55）');
    expect(persons.first.name, '小明', reason: '用户命名不可再生，不因合并丢失');
    expect(persons.first.size, 4, reason: '4 张脸全部归入幸存者');
    final owners = db.db
        .select('SELECT DISTINCT person_id FROM face')
        .map((r) => r['person_id'] as String)
        .toSet();
    expect(owners, {'p9001'});
  });

  // ═══════════════════════════════════════════════════════════════════
  // review-fix-1 S7：用户拆分/合并意图保护（数据层四道门）
  // ═══════════════════════════════════════════════════════════════════

  test('用户拆分双方被标记后，质心合并不把它们并回（未标记对照仍合并）', () async {
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.994, 0.109, 0.0]); // cos≈0.994 > 0.65
    for (final (id, vec) in [('u1', vA), ('u2', vB)]) {
      db.photoMeta.upsert(makePhoto(id));
      db.faceDao.insertFaces([
        FaceRow(id: '$id#0', photoId: id, personId: 'p$id',
            vec: vec, score: 0.9,
            bbox: [0, 0, 100, 100], eyeRatio: 0.5),
      ], photoId: id);
    }
    db.faceDao.insertPerson(PersonRow(
        id: 'pu1', centroid: vA, size: 1, userTouched: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'pu2', centroid: vB, size: 1, userTouched: true));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    svc.runCentroidMergePass();
    expect(db.faceDao.listPersons().length, 2,
        reason: '用户拆分的双方即使质心极近也不得被后台合并');

    // 对照：清掉标记后同一通道照常合并。
    db.faceDao.updatePerson('pu1', userTouched: false);
    db.faceDao.updatePerson('pu2', userTouched: false);
    svc.runCentroidMergePass();
    expect(db.faceDao.listPersons().length, 1,
        reason: '未标记对照仍按质心阈值合并');
  });

  test('_refineSettlement 不把被标记源/目标自省并回', () async {
    final vA = pad3to512([1.0, 0.0, 0.0]);
    final vB = pad3to512([0.9, 0.436, 0.0]);
    final vC = pad3to512([0.0, 1.0, 0.0]);
    for (final (id, vec, pid) in [
      ('r1', vA, 'pr1'),
      ('r2', vB, 'pr2'),
      ('r3', vC, 'pr3'),
    ]) {
      db.photoMeta.upsert(makePhoto(id));
      db.faceDao.insertFaces([
        FaceRow(id: '$id#0', photoId: id, personId: pid,
            vec: vec, score: 0.9, bbox: [0, 0, 100, 100], eyeRatio: 0.5),
      ], photoId: id);
    }
    db.faceDao.insertPerson(PersonRow(
        id: 'pr1', centroid: vA, size: 1, userTouched: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'pr2', centroid: vB, size: 1, userTouched: true));
    db.faceDao.insertPerson(PersonRow(
        id: 'pr3', centroid: vC, size: 1));
    // 先断言 DAO 守卫本身挡住被标记源/目标的挪脸（自省选择门在抛错前跳过）。
    expect(() => db.faceDao.moveFaceToPerson('r1#0', 'pr2',
        enforceUserTouched: true), throwsStateError);
    final svc = FaceService(
        db, _MultiFaceClient({'r1': [vA], 'r2': [vB], 'r3': [vC]}),
        '${tmp!.path}/faces');
    db.db.execute("UPDATE face_meta SET status = 'todo' WHERE photo_id = 'r3'");
    await svc.processAll();
    final owners = {for (final f in db.faceDao.listAllFaces()) f.id: f.personId};
    expect(owners['r1#0'], 'pr1', reason: '被标记源脸不参与自省');
    expect(owners['r2#0'], 'pr2', reason: '被标记目标不收留自省脸');
    expect(db.faceDao.listPersons().map((p) => p.id), contains('pr2'),
        reason: '被标记人物壳不得被自省删掉');
  });

  test('被标记的具名空人物不收留新脸（assignCentroid 独立门）', () async {
    final v = pad3to512([1.0, 0.0, 0.0]);
    db.photoMeta.upsert(makePhoto('adopt'));
    db.faceDao.insertPerson(PersonRow(
        id: 'pAdopt', name: '已拆分', centroid: v, size: 0,
        userTouched: true));
    final svc = FaceService(db, null, '${tmp!.path}/faces');
    await svc.ingestFaces('adopt', [ef(v)], 1000, 1000);
    final owners = db.faceDao.listAllFaces().map((f) => f.personId).toSet();
    expect(owners.contains('pAdopt'), isFalse,
        reason: '用户标记过的空具名人物不得凭历史质心收留陌生脸');
    expect(db.faceDao.listPersons().any((p) => p.id == 'pAdopt'), isTrue,
        reason: '人物壳保留');
  });

}

/// 构造与 x 轴基准 [1,0,…] 夹角余弦等于指定值的单位向量（512 维）。
Float32List _makeVecFromCos(double targetCos) {
  // 目标向量 = [targetCos, sqrt(1-targetCos^2), 0, 0…]
  final v = Float32List(512);
  v[0] = targetCos;
  v[1] = sqrt(1.0 - targetCos * targetCos);
  var n = 0.0;
  for (final x in v) {
    n += x * x;
  }
  n = sqrt(n);
  return Float32List.fromList([for (final x in v) x / n]);
}

/// 计算两向量的余弦相似度。
double _cosine(Float32List a, Float32List b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na <= 0 || nb <= 0) return -1;
  return dot / (sqrt(na) * sqrt(nb));
}
