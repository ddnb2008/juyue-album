/// S9（review-fix-1 L5）：人脸质心合并只在批末跑一次。
/// 真实云档 enrich 路径驱动 _ingestFacesFor 落脸，记录注入 fake 服务的
/// runCentroidMergePass 调用次数；四条用例 + 一条 fake 在场预检。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/face_service.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 唯一覆写合并方法的假服务：所有真实摄入/聚类路径保持原样，只数批末调用。
class FakeFaceMergeService extends FaceService {
  FakeFaceMergeService(super.db, super.client, super.facesDir);

  int runCentroidMergePassCalls = 0;
  void Function()? onMerge;

  @override
  void runCentroidMergePass() {
    runCentroidMergePassCalls++;
    onMerge?.call();
  }
}

class _FaceClient extends EnrichClient {
  _FaceClient(this.nPhotos) : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  final int nPhotos;
  final List<String> calls = [];

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    calls.add(photoId);
    final faces = photoId == 'p0'
        ? List.generate(nPhotos, (_) => _face(photoId))
        : const <EnrichFace>[];
    return EnrichResult(
      tags: const [
        ['示例', 0.9]
      ],
      top: '示例',
      mainTag: 0,
      ocrText: '',
      nBlocks: 0,
      meanScore: 0,
      density: 0,
      ocrVec: null,
      visualVec: Float32List(1152),
      partial: const [],
      faces: faces,
    );
  }

  static EnrichFace _face(String photoId) => EnrichFace(
        bboxMid: [100.0, 100.0, 180.0, 220.0],
        score: 0.9,
        vec: List<double>.filled(512, 0.01),
        cropB64: '',
        eyeRatio: 0.5,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late File thumb;
  late ProviderContainer container;

  setUp(() {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    tmp = Directory.systemTemp.createTempSync('rf1_face_merge_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  EnrichController makeController(int nPhotos, FakeFaceMergeService fake) {
    for (final id in ['p0', 'p1']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: '$id.jpg',
        sha256: 's$id',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
      ));
    }
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    final c = container.read(enrichControllerProvider.notifier);
    c.debugClient = _FaceClient(nPhotos);
    c.debugRamp = (
      target: 2,
      start: 2,
      step: 2,
      interval: Duration.zero,
    );
    c.debugFaceMergeService = fake;
    return c;
  }

  FakeFaceMergeService makeFake() =>
      FakeFaceMergeService(db, null, '${tmp.path}/faces');

  test('① 同批 N 张脸只在全轮结束点合并一次', () async {
    final fake = makeFake();
    final c = makeController(3, fake);
    await c.start();
    expect(fake.runCentroidMergePassCalls, 1,
        reason: '一批三张脸只在批末合并一次，不逐张跑全库 pass');
    expect(c.debugFaceMergeService, isNull, reason: '结束点必须清空服务引用');
  });

  test('② 两批各一次（第二批前重新注入 fake）', () async {
    final fake = makeFake();
    final c = makeController(2, fake);
    await c.start();
    expect(fake.runCentroidMergePassCalls, 1);
    c.debugFaceMergeService = fake; // 首批结束点已置 null
    db.db.execute('DELETE FROM ocr_meta');
    db.faceDao.wipe();
    await c.start();
    expect(fake.runCentroidMergePassCalls, 2,
        reason: '第二批结束点再次合并，计数与服务均按批原子重置');
  });

  test('③ 零脸批不跑合并', () async {
    final fake = makeFake();
    final c = makeController(0, fake);
    await c.start();
    expect(fake.runCentroidMergePassCalls, 0,
        reason: '无任何脸落库时不做全库合并');
  });

  test('④ 合并执行期间新落库的脸计入下一次结束路径', () async {
    final fake = makeFake();
    final c = makeController(1, fake);
    fake.onMerge = () => c.debugFaceIngestedCount = 1;
    await c.start();
    expect(fake.runCentroidMergePassCalls, 1,
        reason: '合并中新增的脸不得被本次清零吞掉；下一轮结束点再合并一次');
    c.debugFaceMergeService = fake;
    await c.runStreamBatch(StreamEnrichQueue()..close());
    expect(fake.runCentroidMergePassCalls, 2,
        reason: '新增脸在下一结束路径（流式批排空）触发合并');
  });

  test('⑤ 预检：成功摄入后调用的是注入的 fake 而非新建真实服务', () async {
    final fake = makeFake();
    final c = makeController(1, fake);
    await c.start();
    expect(fake.runCentroidMergePassCalls, 1,
        reason: '??= 必须保留注入 fake；无条件赋值会把 fake 换成真实 FaceService');
  });
}
