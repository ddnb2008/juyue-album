/// B6（2026-11-23）回归：流式 enrich 按主键现查，槽位启动后新提交的照片
/// 不再被冻结 metas 快照判 noop；批内零 listAll、每张一次 findLiveById；
/// 期间软删的行不处理。T2 原断言（不重复/skipMap/单调）见
/// stream_enrich_snapshot_test.dart，本文件只新增现查语义的锁。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart' show appDatabaseProvider;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SpyClient extends EnrichClient {
  _SpyClient() : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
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
      faces: const [],
    );
  }
}

/// 计数包装：转发真 DAO，统计 listAll/findLiveById 调用。AppDatabase 字段
/// final，沿用 cluster_controller_test 的 implements + noSuchMethod 惯例。
class _CountingPhotoMetaDao implements PhotoMetaDao {
  _CountingPhotoMetaDao(this._real);

  final PhotoMetaDao _real;
  int listAllCalls = 0;
  /// 第一次 findLiveById 时的 listAllCalls 快照 = 槽位基线完成后的批起点。
  int listAllAtBatchStart = -1;
  int liveCalls = 0;
  final List<String> liveIds = [];

  @override
  List<PhotoMeta> listAll({bool newestFirst = false}) {
    listAllCalls++;
    return _real.listAll(newestFirst: newestFirst);
  }

  @override
  PhotoMeta? findLiveById(String id) {
    if (listAllAtBatchStart < 0) listAllAtBatchStart = listAllCalls;
    liveCalls++;
    liveIds.add(id);
    return _real.findLiveById(id);
  }

  @override
  PhotoMeta? findById(String id) => _real.findById(id);

  @override
  void clearCarrier(String id) => _real.clearCarrier(id);

  @override
  dynamic noSuchMethod(Invocation invocation) {
throw UnimplementedError('未预期的 DAO 调用 ${invocation.memberName}');
  }
}

class _ProbeDb implements AppDatabase {
  _ProbeDb(this._real, this.photoMeta);

  final AppDatabase _real;

  @override
  final PhotoMetaDao photoMeta;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    // 只转发 enrich 控制器实际读取的 getter（枚举自 db.<x> grep）。
    switch (invocation.memberName) {
      case #db:
        return _real.db;
      case #dedupMerge:
        return _real.dedupMerge;
      case #faceDao:
        return _real.faceDao;
      case #fileName:
        return _real.fileName;
      case #ocrFullVec:
        return _real.ocrFullVec;
      case #ocrMeta:
        return _real.ocrMeta;
      case #photoTag:
        return _real.photoTag;
      case #visualVec:
        return _real.visualVec;
      case #close:
        return _real.close();
      default:
        throw UnimplementedError('未预期的 AppDatabase 调用 ${invocation.memberName}');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase realDb;
  late _CountingPhotoMetaDao metaDao;
  late ProviderContainer container;
  late File thumb;

  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
    tmp = Directory.systemTemp.createTempSync('l5_live_lookup_test');
    realDb = AppDatabase.openAt(File('${tmp.path}/album.db'));
    metaDao = _CountingPhotoMetaDao(realDb.photoMeta);
    thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => _ProbeDb(realDb, metaDao)),
    ]);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    container.dispose();
    realDb.close();
    tmp.deleteSync(recursive: true);
  });

  void insert(String id) {
    realDb.photoMeta.upsert(PhotoMeta(
      id: id,
      path: '$id.jpg',
      sha256: 's$id',
      modality: MediaModality.photo,
      thumbPath: thumb.path,
      kind: 'video',
    ));
  }

  EnrichController makeController(_SpyClient spy) {
    final c = container.read(enrichControllerProvider.notifier);
    c.debugClient = spy;
    c.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );
    return c;
  }

  test('① worker 启动后新入库的照片照常被 enrich（非 noop）', () async {
    insert('p0');
    final spy = _SpyClient();
    final c = makeController(spy);
    final q = StreamEnrichQueue();
    q.enqueue(['p0']);
    // 利用 enqueue 的逐页原子性：先塞 p0，启动 worker 后延迟再塞 p1。
    final running = c.runStreamBatch(q);
    await Future<void>.delayed(Duration.zero);
    insert('p1');
    q.enqueue(['p1']);
    q.close();
    await running;
    expect(spy.calls, unorderedEquals(['p0', 'p1']),
        reason: '槽位启动后提交的照片不能被冻结快照判 noop');
    expect(realDb.ocrMeta.donePhotoIds(), containsAll(['p0', 'p1']));
  });

  test('② 期间软删的行不通过 findLiveById 返回也不入队处理', () async {
    insert('p0');
    insert('gone');
    realDb.photoMeta.markDeleted(['gone']);
    expect(metaDao.findLiveById('gone'), isNull);
    expect(realDb.photoMeta.findById('gone')!.deleted, isTrue,
        reason: 'findById 仍可见软删行');
    final spy = _SpyClient();
    final c = makeController(spy);
    final q = StreamEnrichQueue();
    q.enqueue(['gone', 'p0']);
    q.close();
    await c.runStreamBatch(q);
    expect(spy.calls, ['p0']);
  });

  test('③ 批内 listAll=0、每张恰好一次 findLiveById', () async {
    insert('p0');
    insert('p1');
    final spy = _SpyClient();
    final c = makeController(spy);
    // 基线 _confirmedDoneCount 自身恰一次 listAll（合法）；批起点=第一次
    // findLiveById，断言批内增量恒 0。
    final q = StreamEnrichQueue();
    q.enqueue(['p0', 'p1']);
    q.close();
    await c.runStreamBatch(q);
    expect(metaDao.listAllAtBatchStart, greaterThanOrEqualTo(0));
    expect(metaDao.listAllCalls - metaDao.listAllAtBatchStart, 0,
        reason: 'T2 断言更新：批级处理期间零 listAll（基线除外）');
    expect(metaDao.liveCalls, 2);
    expect(metaDao.liveIds, unorderedEquals(['p0', 'p1']));
  });
}
