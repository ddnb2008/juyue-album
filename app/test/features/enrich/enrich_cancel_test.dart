// T24（B-R9）：enrich 生产取消管线。requestCancel() → sweepRound worker
// 循环顶轮询 cancelRequested → 在途张完成后停；取消=正常终态 done 且旗标
// 复位、未提交照片留 todo。harness 沿 enrich_progress_accumulator_test
// （云档 debugClient 缝 / 本地档 debugLocalRunner 缝 / video+真 thumb 惰性
// AssetEntity / gate 通道 mock）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('本地档取消（debugLocalRunner 缝）', () {
    const gateChannel = MethodChannel('album/gate');
    late Directory tmp;
    late AppDatabase db;
    late File thumb;
    late ProviderContainer container;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      tmp = Directory.systemTemp.createTempSync('enrich_cancel_local_');
      db = AppDatabase.openAt(File('${tmp.path}/album_local_egg2.db'));
      thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, (call) async =>
              call.method == 'check' ? {'charging': true, 'wifi': true} : null);
    });

    tearDown(() {
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, null);
    });

    void seed(int n) {
      for (var i = 0; i < n; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          // video+真 thumb 使 AssetEntity.fromId 保持惰性（R5 契约）。
          kind: 'video',
          thumbPath: thumb.path,
          width: 100,
          height: 100,
        ));
      }
    }

    EnrichController makeController(LocalEnrichRunner runner) {
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugLocalRunner = runner;
      return c;
    }

    test('T1: start 后 worker 生成前请求取消 → 0 张处理，终态 done 且旗标复位', () async {
      seed(5);
      final runner = _FakeLocalRunner(db: db);
      final c = makeController(runner);
      // start() 同步置 phase=running 后才在首个 await 挂起——下一行的
      // requestCancel 恒落在 worker 生成之前（确定性时序）。
      final run = c.start();
      c.requestCancel();
      c.requestCancel(); // 幂等
      final failed = await run;

      expect(failed, isEmpty);
      expect(runner.enrichOneCalls, isEmpty);
      expect(c.state.phase, EnrichPhase.done);
      expect(c.state.cancelRequested, isFalse);
      expect(c.state.done, 0);
      expect(c.state.totalAll, 5);
    });

    test('T1b: 启动窗取消终态带 cancelled 标记（#31）——与全量成功可区分',
        () async {
      seed(5);
      final runner = _FakeLocalRunner(db: db);
      final c = makeController(runner);
      final run = c.start();
      c.requestCancel();
      final failed = await run;

      expect(failed, isEmpty);
      expect(c.state.phase, EnrichPhase.done);
      // #31：取消的终态不再与成功完成逐字段相同——cancelled 标记在场。
      expect(c.state.cancelled, isTrue);
      expect(c.state.cancelRequested, isFalse);
    });

    test('T2: 运行中请求取消 → 首张在途完成后停，其余 49 张留待下轮', () async {
      seed(50);
      late EnrichController c;
      final runner =
          _FakeLocalRunner(db: db, onFirstCall: () => c.requestCancel());
      c = makeController(runner);
      final failed = await c.start();

      // 首张在途完成落库后，全员在循环顶停：p1..p49 不再碰。
      expect(runner.enrichOneCalls, ['p0']);
      expect(failed, isEmpty);
      expect(c.state.phase, EnrichPhase.done);
      expect(c.state.cancelRequested, isFalse);
      // 已提交行保留、剩余照片留 todo：终态校准回 DB 真值 1/50。
      expect(c.state.done, 1);
      expect(c.state.totalAll, 50);
      expect(db.visualVec.loadIds(), equals({'p0'}));
    });

    test('T3: idle 态 requestCancel → no-op，state 原样不动', () {
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      final before = c.state;
      c.requestCancel();
      expect(c.state.phase, EnrichPhase.idle);
      expect(c.state.cancelRequested, isFalse);
      expect(identical(c.state, before), isTrue);
    });
  });

  group('云档补扫取消（debugClient 缝）', () {
    const gateChannel = MethodChannel('album/gate');
    late Directory tmp;
    late AppDatabase db;
    late File thumb;
    late ProviderContainer container;

    setUp(() {
      SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
      tmp = Directory.systemTemp.createTempSync('enrich_cancel_cloud_');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
      thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    });

    tearDown(() {
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(gateChannel, null);
    });

    test('T4: 补扫轮请求取消 → 补扫停在当轮，未落行照片留待下轮', () async {
      for (var i = 0; i < 2; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          kind: 'video',
          thumbPath: thumb.path,
        ));
      }
      late final EnrichController c;
      // 主轮 2 张全 ocr 泳道 partial → 补扫门控触发；补扫首张（第 3 次
      // 调用）同步置取消 → 补扫第二张不再跑。单 worker ramp，时序确定。
      final client = _OcrPartialClient(
        cancelOnCall: 3,
        onCancel: () => c.requestCancel(),
      );
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      c = container.read(enrichControllerProvider.notifier);
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );

      final failed = await c.start();

      // 主轮 p0+p1（2 次）+ 补扫 p0（1 次，调用中置取消）→ 补扫 p1 未跑。
      expect(client.calls, ['p0', 'p1', 'p0']);
      expect(failed, isEmpty);
      expect(c.state.phase, EnrichPhase.done);
      expect(c.state.cancelRequested, isFalse);
      // ocr 泳道 partial → ocr 行未落 → 两张都留 todo（终态 done=0）。
      expect(db.ocrMeta.donePhotoIds(), isEmpty);
      expect(c.state.done, 0);
      expect(c.state.totalAll, 2);
    });

    test('网络镜 F2：429 按 Retry-After 让一拍，不零退避连打', () async {
      // 限流窗形态：服务端对每请求回 429 + Retry-After: 1。
      // 修前 worker 只计数就 continue，48 worker 对剩余 todo 全速连打，
      // 每发完整上传 ~300KB 再吃 429。修后每张至少间隔 Retry-After。
      for (var i = 0; i < 2; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'r$i',
          path: 'r$i',
          sha256: 'rs$i',
          modality: MediaModality.photo,
          kind: 'video',
          thumbPath: thumb.path,
        ));
      }
      final client = _Always429Client();
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );

      final sw = Stopwatch()..start();
      final failed = await c.start();
      sw.stop();

      expect(client.calls, 2, reason: '两张都试过（失败≠跳过）');
      expect(failed, hasLength(2));
      expect(sw.elapsed, greaterThanOrEqualTo(const Duration(seconds: 1)),
          reason: 'Retry-After 必须被消费；零退避=全速烧配额（F2）');
    });
  });
}

class _Always429Client extends EnrichClient {
  _Always429Client()
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  int calls = 0;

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
    calls++;
    throw EnrichHttpException(
        statusCode: 429,
        body: 'rate limited',
        retryAfter: const Duration(seconds: 1));
  }
}

/// 本地档 fake（enrich_gate_test/accumulator 先例）：记录调用；可选首调
/// 回调（同步置取消旗标，时序确定）；同口径落 visual_vec 行使进度分子可推进。
class _FakeLocalRunner extends LocalEnrichRunner {
  _FakeLocalRunner({this.db, this.onFirstCall})
      : super(
          embedder: _FakeEmbed(),
          photoTagDao: PhotoTagDao(sqlite3.openInMemory()),
          visualVecStore: VecStore(sqlite3.openInMemory(), table: 'visual_vec'),
        );

  final AppDatabase? db;
  final void Function()? onFirstCall;
  final List<String> enrichOneCalls = [];

  @override
  Future<LocalEnrichResult> enrichOne({
    int? width,
    int? height,
    required String photoId,
    required String imagePath,
  }) async {
    enrichOneCalls.add(photoId);
    if (enrichOneCalls.length == 1) onFirstCall?.call();
    db?.visualVec.upsert(photoId, Float32List(768));
    return const LocalEnrichResult(
      rawTags: [],
      mainTag: 0,
      visualVec: null,
      partial: [],
    );
  }
}

/// 云档 fake（R5 契约：health+enrichOne 全覆写，否则打真公网）：恒返 ocr
/// 泳道 partial（触发补扫门控）；第 cancelOnCall 次调用同步执行 onCancel。
class _OcrPartialClient extends EnrichClient {
  _OcrPartialClient({
    required this.cancelOnCall,
    required this.onCancel,
  }) : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  final int cancelOnCall;
  final void Function() onCancel;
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
    if (calls.length == cancelOnCall) onCancel();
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
      partial: const ['ocr:x'],
      faces: const [],
    );
  }
}

class _FakeEmbed extends EggVisionEmbed {
  _FakeEmbed() : super(visionModelPath: '', textModelPath: '');

  @override
  Future<Float32List> embed(String imagePath) async => Float32List(768);
}
