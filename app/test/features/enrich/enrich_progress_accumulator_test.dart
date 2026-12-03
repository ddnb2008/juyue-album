// T3a（P0-3 上）：固定分母/累计进度快照 + 共享累加器 + 终态校准。
// 云档 fixture 契约（R5）：cloud prefs / album.db / video+真 thumb /
// fake health+enrichOne / 合法向量维度 / debugClient 缝；本地档走
// debugLocalRunner 缝（强制真实进度断言，无条件跳过）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('固定分母快照（纯函数）', () {
    test('部分完成：(doneBase:6,totalAll:10)，同库重调同值', () {
      final snap = enrichProgressSnapshot(totalAll: 10, todoLength: 4);
      expect(snap.doneBase, 6);
      expect(snap.totalAll, 10);
      expect(enrichProgressSnapshot(totalAll: 10, todoLength: 4), snap);
    });

    test('跨启动续接：追加 1 张完成后分数严格增', () {
      expect(enrichProgressSnapshot(totalAll: 10, todoLength: 4).doneBase,
          lessThan(enrichProgressSnapshot(totalAll: 10, todoLength: 3).doneBase));
    });
  });

  group('enrichTodoFor/enrichDoneSetFor 同源判据（云档/本地档各一例）', () {
    late AppDatabase db;
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('t3a_pure_');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    });
    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    List<PhotoMeta> seed(int n, String thumb) {
      final metas = <PhotoMeta>[];
      for (var i = 0; i < n; i++) {
        final m = PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          thumbPath: thumb,
        );
        metas.add(m);
        db.photoMeta.upsert(m);
      }
      return metas;
    }

    void markOcrDone(String id) => db.ocrMeta.upsert(OcrRow(
          photoId: id,
          text: '',
          density: 0,
          nBlocks: 0,
          status: 'done',
          source: 'test',
        ));

    test('云档：6 张有 OCR 完成行 → todo=4，快照基数 6', () {
      final metas = seed(10, '/tmp/t3a.jpg');
      for (var i = 0; i < 6; i++) {
        markOcrDone('p$i');
      }
      final doneSet = enrichDoneSetFor(
          db: db,
          metas: metas,
          mode: ActiveMode.cloud,
          localOcrInstalled: false,
          localFaceInstalled: false);
      final todo = enrichTodoFor(metas: metas, doneSet: doneSet);
      expect(todo.length, 4);
      expect(enrichProgressSnapshot(totalAll: metas.length, todoLength: todo.length),
          (doneBase: 6, totalAll: 10));
    });

    test('本地档：三班装齐 6 张 → todo=4，快照基数 6', () {
      final metas = seed(10, '/tmp/t3a.jpg');
      for (var i = 0; i < 6; i++) {
        db.visualVec.upsert('p$i', Float32List(768));
        markOcrDone('p$i');
        db.faceDao.upsertMeta(
            FaceMetaRow(photoId: 'p$i', status: 'done', nFaces: 0));
      }
      final doneSet = enrichDoneSetFor(
          db: db,
          metas: metas,
          mode: ActiveMode.local,
          localOcrInstalled: true,
          localFaceInstalled: true);
      final todo = enrichTodoFor(metas: metas, doneSet: doneSet);
      expect(todo.length, 4);
      expect(enrichProgressSnapshot(totalAll: metas.length, todoLength: todo.length),
          (doneBase: 6, totalAll: 10));
    });
  });

  group('云档真 controller（R5）', () {
    const gateChannel = MethodChannel('album/gate');
    late AppDatabase db;
    late Directory tmp;
    late File thumb;
    late _FakeEnrichClient client;
    late ProviderContainer container;

    setUp(() {
      SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
      tmp = Directory.systemTemp.createTempSync('t3a_cloud_');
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

    EnrichController startController(int n, _FakeEnrichClient fake) {
      for (var i = 0; i < n; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          // video+真 thumb 使 AssetEntity.fromId 保持惰性（R5）。
          kind: 'video',
          thumbPath: thumb.path,
        ));
      }
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = fake;
      // 生产 48/8/8/15 零改动；测试缝小步长+零延迟免 ≥75s（R5/D1）。
      c.debugRamp = (
        target: 2,
        start: 2,
        step: 2,
        interval: Duration.zero,
      );
      return c;
    }

    test('2-worker 交错：done 全程非降、终态校准回 DB 真值', () async {
      client = _FakeEnrichClient(
          failing: <String>{},
          delayFor: (id) => id == 'p0'
              ? const Duration(milliseconds: 30)
              : Duration.zero);
      final c = startController(10, client);
      final samples = <int>[];
      container.listen(enrichControllerProvider, (_, next) {
        samples.add(next.done);
      }, fireImmediately: true);
      await c.start();
      for (var i = 1; i < samples.length; i++) {
        expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
      }
      expect(samples.length, greaterThan(2)); // 2 worker 交错有中间态
      expect(c.state.doneBase, 0);
      expect(c.state.totalAll, 10);
      expect(c.state.done, 10); // remaining=0 → 校准 X=Y
      expect(client.calls.length, 10);
    });

    test('face 泳道 partial 不落 done 行：终态不虚报 100%', () async {
      client = _FakeEnrichClient(
        failing: <String>{},
        partialFor: (id) => id == 'p0' ? const ['face:down'] : const [],
      );
      final c = startController(3, client);
      final failed = await c.start();
      expect(failed, isEmpty);
      expect(client.calls.length, 3);
      // p0 无 ocr 行 → 仍在 todo；DB 真值 = 2/3。
      expect(db.ocrMeta.donePhotoIds(), {'p1', 'p2'});
      expect(c.state.done, 2);
      expect(c.state.totalAll, 3);
    });

    test('ocr 泳道 partial 补扫 + 一张持续失败：终态 9/10', () async {
      client = _FakeEnrichClient(
        failing: <String>{'p9'},
        alwaysFailing: const {'p9'},
        partialFor: (id) => id == 'p0' &&
                client.calls.where((c) => c == id).length == 1
            ? const ['ocr:down']
            : const [],
      );
      final c = startController(10, client);
      final samples = <int>[];
      container.listen(enrichControllerProvider, (_, next) {
        samples.add(next.done);
      }, fireImmediately: true);
      final failed = await c.start();
      expect(failed, ['p9']);
      expect(client.calls.where((id) => id == 'p0').length, 2);
      for (var i = 1; i < samples.length; i++) {
        expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
      }
      // DB 真值：除 p9 外 9 张落 ocr done 行；补扫不会把 p0 数两次。
      expect(db.ocrMeta.donePhotoIds().length, 9);
      expect(c.state.done, 9);
      expect(c.state.totalAll, 10);
      expect(c.state.failed, 1);
    });

    test('doneBase>0 + partial：终态按 DB 绝对完成数校准且 clamp 不虚报', () async {
      // 启动前 6 张已有完成行 → doneBase=6、todo=4；p6 face partial 不落行。
      for (var i = 0; i < 6; i++) {
        db.ocrMeta.upsert(OcrRow(
            photoId: 'p$i',
            text: '',
            density: 0,
            nBlocks: 0,
            status: 'done',
            source: 'test'));
      }
      client = _FakeEnrichClient(
        failing: <String>{},
        partialFor: (id) => id == 'p6' ? const ['face:down'] : const [],
      );
      final c = startController(10, client);
      await c.start();
      expect(c.state.doneBase, 6);
      expect(c.state.totalAll, 10);
      expect(db.ocrMeta.donePhotoIds().length, 9);
      expect(c.state.done, 9); // 运行中新增 3 张，终态 DB 真值 9
    });

    test('limit 截断：终态仍按库内 DB 真值校准', () async {
      client = _FakeEnrichClient(failing: <String>{});
      final c = startController(10, client);
      final failed = await c.start(limit: 3);
      expect(failed, isEmpty);
      expect(client.calls.length, 3);
      expect(c.state.doneBase, 0);
      expect(c.state.totalAll, 10);
      expect(c.state.done, 3); // 仅 3 张被处理，其余 7 张仍在 todo
    });

    test('10 张 3 败补扫：reids 恰为那 3 张，救回后 done 单调不降', () async {
      final doomed = <String>{'p2', 'p5', 'p8'};
      client = _FakeEnrichClient(failing: doomed);
      final c = startController(10, client);
      final samples = <int>[];
      container.listen(enrichControllerProvider, (_, next) {
        samples.add(next.done);
      }, fireImmediately: true);
      final failed = await c.start();
      expect(failed, isEmpty); // 补扫全部救回
      expect(client.retried.toSet(), doomed); // reids 恰为那 3 张
      for (var i = 1; i < samples.length; i++) {
        expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
      }
      expect(c.state.done, 10);
      expect(c.state.failed, 0);
      expect(client.calls.where((id) => doomed.contains(id)).length, 6);
    });
  });

  group('本地档进度推进（强制，R5）', () {
    const gateChannel = MethodChannel('album/gate');
    late AppDatabase db;
    late Directory tmp;
    late File thumb;
    late ProviderContainer container;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      tmp = Directory.systemTemp.createTempSync('t3a_local_');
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

    test('本地分支 state.done 随成功处理推进（无跳过/豁免）', () async {
      final runner = _FakeLocalRunner(db: db);
      for (var i = 0; i < 3; i++) {
        db.photoMeta.upsert(PhotoMeta(
          id: 'p$i',
          path: 'p$i',
          sha256: 's$i',
          modality: MediaModality.photo,
          kind: 'video',
          thumbPath: thumb.path,
          width: 100,
          height: 100,
        ));
      }
      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugLocalRunner = runner;
      final samples = <int>[];
      container.listen(enrichControllerProvider, (_, next) {
        samples.add(next.done);
      }, fireImmediately: true);
      await c.start();
      expect(runner.enrichOneCalls.length, 3);
      expect(samples, contains(1)); // 运行中真的推进，而非只在终态校准
      expect(samples, contains(2));
      expect(c.state.done, 3);
      expect(c.state.totalAll, 3);
    });
  });
}

/// R5 契约：同时覆写 health()（否则 start() 打真公网）与 enrichOne()。
class _FakeEnrichClient extends EnrichClient {
  _FakeEnrichClient({
    required Set<String> failing,
    Set<String> alwaysFailing = const <String>{},
    Duration Function(String id)? delayFor,
    List<String> Function(String id)? partialFor,
    Duration Function(String id)? delay,
    List<String> Function(String id)? partial,
  })  : _delay = delay ?? delayFor ?? _noDelay,
        _partialFor = partial ?? partialFor ?? _noPartial,
        super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test') {
    _failing = failing;
    _alwaysFailing = alwaysFailing;
  }

  static Duration _noDelay(String id) => Duration.zero;
  static List<String> _noPartial(String id) => const [];

  late final Set<String> _failing;
  late final Set<String> _alwaysFailing;
  final Duration Function(String id) _delay;
  final List<String> Function(String id) _partialFor;
  final List<String> calls = [];
  final List<String> retried = [];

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
    if (calls.where((id) => id == photoId).length > 1) retried.add(photoId);
    await Future.delayed(_delay(photoId));
    final firstTry = calls.where((id) => id == photoId).length == 1;
    if ((firstTry && _failing.contains(photoId)) ||
        _alwaysFailing.contains(photoId)) {
      throw const SocketException('模拟瞬态失败');
    }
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
      partial: _partialFor(photoId),
      faces: const [],
    );
  }
}

/// 本地档 debugLocalRunner 缝（enrich_gate_test.dart 先例）：与真
/// LocalEnrichRunner 同口径落 visual_vec 行，使 DB 派生进度分子可推进。
class _FakeLocalRunner extends LocalEnrichRunner {
  _FakeLocalRunner({required this._db})
      : super(
          embedder: _FakeEmbed(),
          photoTagDao: PhotoTagDao(sqlite3.openInMemory()),
          visualVecStore: VecStore(sqlite3.openInMemory(), table: 'visual_vec'),
        );

  final AppDatabase _db;
  final List<String> enrichOneCalls = [];

  @override
  Future<LocalEnrichResult> enrichOne({
    int? width,
    int? height,
    required String photoId,
    required String imagePath,
  }) async {
    enrichOneCalls.add(photoId);
    // 三 worker 错峰落库：controller 的 publishProgress 在 enrichOne
    // 返回后按 DB 真值写 1→2→3，中间态稳定可观测（R5 运行中推进）。
    final n = int.parse(photoId.substring(1));
    await Future<void>.delayed(Duration(milliseconds: 20 * (n + 1)));
    _db.visualVec.upsert(photoId, Float32List(768));
    return const LocalEnrichResult(
      rawTags: [],
      mainTag: 0,
      visualVec: null,
      partial: [],
    );
  }
}

class _FakeEmbed extends EggVisionEmbed {
  _FakeEmbed() : super(visionModelPath: '', textModelPath: '');

  @override
  Future<Float32List> embed(String imagePath) async =>
      Float32List.fromList(List.filled(768, 0.1));
}
