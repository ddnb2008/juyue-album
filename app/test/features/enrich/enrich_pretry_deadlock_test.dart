// Wave1 T3（#13）：enrich 启动前 await 抛错不得把相位永久钉在 running，
// 并发 start() 必须等待同一在途轮的结果而非静默返空假成功。
// 用例全部驱动生产类（真 ProviderContainer / 真 DB / 真 runner 缝），
// 断言区分「真结果」与空列表假成功；变异复验见任务报告。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
  });

  group('EnrichController 启动前异常', () {
    test('DB provider 抛错：落 error 相位，且重试能真正跑完一轮', () async {
      final db = _newDb();
      final thumb = _seed(db, 1);
      // 第一次 start 的 DB provider 抛错（模拟 DB 打开/平台通道异常）。
      final failing = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith(
            (ref) async => throw StateError('模拟 DB 打开失败')),
      ]);
      addTearDown(failing.dispose);
      final failedController =
          failing.read(enrichControllerProvider.notifier);
      await expectLater(failedController.start(), throwsStateError);
      expect(failedController.state.phase, isNot(EnrichPhase.running),
          reason: '启动前异常不得让相位永远卡在 running');
      expect(failedController.state.phase, EnrichPhase.error,
          reason: '应向用户暴露失败而非假装完成');

      // 用户可见后果：故障恢复后换一个合法库重试，不能立即返空假成功。
      final healthy = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(healthy.dispose);
      final retry = healthy.read(enrichControllerProvider.notifier);
      retry.debugClient = _SlowOkClient();
      retry.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      final result = await retry.start();
      expect(result, isEmpty, reason: '一轮真跑完全成功');
      expect(retry.state.phase, EnrichPhase.done);
      expect(db.ocrMeta.donePhotoIds(), {'p0'},
          reason: '必须真的处理了照片，而非空列表假成功');
      expect(File(thumb).existsSync(), isTrue);
    });

    test('同一实例：DB 抛错后原地换档重试，相位不再阻塞', () async {
      final db = _newDb();
      _seed(db, 1);
      // 用可变覆写缝让同一 ProviderContainer 先抛后返合法 DB：
      // 控制器 _run 每轮重新读 appDatabaseProvider.future。
      var fail = true;
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async {
          if (fail) throw StateError('模拟 DB 锁');
          return db;
        }),
      ]);
      addTearDown(container.dispose);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = _SlowOkClient();
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      await expectLater(c.start(), throwsStateError);
      expect(c.state.phase, EnrichPhase.error);
      fail = false;
      // FutureProvider 会缓存首轮的失败态，显式失效后重读才是合法 DB。
      container.invalidate(appDatabaseProvider);
      await c.start();
      expect(c.state.phase, EnrichPhase.done);
      expect(db.ocrMeta.donePhotoIds(), {'p0'},
          reason: '旧代码会永久 running 且后续 start 全返 []');
    });
  });

  group('并发 start() 共享在途结果', () {
    test('EnrichController：第二轮等待首轮结果，不返空假成功', () async {
      final db = _newDb();
      _seed(db, 1);
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      final c = container.read(enrichControllerProvider.notifier);
      final client = _SlowOkClient(delay: const Duration(milliseconds: 60));
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      final first = c.start();
      // 让首轮至少进入 worker（小 ramp + 客户端延迟），再发第二次。
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final second = c.start();
      final r1 = await first;
      final r2 = await second;
      expect(identical(r1, r2), isTrue,
          reason: '两次调用应共享同一轮的失败 id 列表对象');
      expect(client.calls, 1, reason: '不得双跑同一张照片');
      expect(c.state.phase, EnrichPhase.done);
    });

    test('EnrichController：失败 id 列表也传给第二轮，空列表假成功会红', () async {
      final db = _newDb();
      _seed(db, 2);
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      final c = container.read(enrichControllerProvider.notifier);
      final client = _OneFailedClient(delay: const Duration(milliseconds: 60));
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      final first = c.start();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final second = c.start();
      final r1 = await first;
      final r2 = await second;
      expect(identical(r1, r2), isTrue);
      expect(r1, contains('p1'), reason: '首轮真实失败 id 必须原样传给第二轮');
      expect(r2, contains('p1'));
    });

    test('EnrichController：一轮结束后新 start() 是新一轮', () async {
      final db = _newDb();
      _seed(db, 1);
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = _SlowOkClient();
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      await c.start();
      // 删掉 ocr 行使照片重新入 todo；若 _inFlight 未清空，本轮会被吞掉。
      db.db.execute("DELETE FROM ocr_meta WHERE photo_id = 'p0'");
      final client2 = _SlowOkClient();
      c.debugClient = client2;
      await c.start();
      expect(client2.calls, 1, reason: '前一轮结束后必须能重新跑');
    });

    test('LocalEnrichSession：并发两轮共享同一失败 id 列表，门控只跑一次', () async {
      final fx = _SessionFixture();
      final session = LocalEnrichSession(
        runner: fx.runner,
        gateFn: () async {
          fx.gateCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return (charging: true, wifi: true);
        },
      );
      // imagePaths 只是 runner 替身的形参，不触盘、不解码文件。
      final first = session.start(photoIds: const ['p1'], imagePaths: const ['/不触盘/1.jpg']);
      final second = session.start(photoIds: const ['p1'], imagePaths: const ['/不触盘/1.jpg']);
      final r1 = await first;
      final r2 = await second;
      expect(identical(r1, r2), isTrue);
      expect(r1, ['p1'], reason: '第二轮空列表假成功在此断言下会红');
      expect(r2, ['p1']);
      expect(fx.gateCalls, 1, reason: '门控在首个 await 前被同步 guard 封住');
      expect(fx.runner.calls, 1);
      expect(session.state.phase, EnrichPhase.done);
    });

    test('LocalEnrichSession：门控抛错后相位复位，可再次启动', () async {
      final fx = _SessionFixture();
      var fail = true;
      final session = LocalEnrichSession(
        runner: fx.runner,
        gateFn: () async {
          if (fail) throw StateError('模拟门控平台通道异常');
          return (charging: true, wifi: true);
        },
      );
      await expectLater(
          session.start(photoIds: const ['p1'], imagePaths: const ['/不触盘/1.jpg']),
          throwsStateError);
      expect(session.state.phase, isNot(EnrichPhase.running));
      expect(session.state.phase, EnrichPhase.idle);
      fail = false;
      final result = await session.start(
          photoIds: const ['p1'], imagePaths: const ['/不触盘/1.jpg']);
      expect(result, ['p1'], reason: '重试必须真跑而非返空假成功');
      expect(fx.runner.calls, 1);
    });
  });
}

/// 临时真库 + 一张 video 行（绕过 AssetEntity 平台通道，thumb 真实落盘）。
AppDatabase _newDb() {
  final tmp = Directory.systemTemp.createTempSync('w1t3_pretry_');
  final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return db;
}

String _seed(AppDatabase db, int n) {
  final tmp = Directory(db.file.parent.path);
  final thumb = File('${tmp.path}/thumb.jpg')
    ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xE0]);
  for (var i = 0; i < n; i++) {
    db.photoMeta.upsert(PhotoMeta(
      id: 'p$i',
      path: 'p$i',
      sha256: 's$i',
      modality: MediaModality.photo,
      kind: 'video',
      thumbPath: thumb.path,
    ));
  }
  return thumb.path;
}

/// 云档假客户端：health/enrichOne 全覆写（R5 契约，零公网请求）。
/// 所有失败都走响应 partial 或异常，不触真网络。
class _SlowOkClient extends EnrichClient {
  _SlowOkClient({this.delay = Duration.zero})
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  final Duration delay;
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
    await Future<void>.delayed(delay);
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

/// p1 恒失败（普通异常，不触发 429 补扫退避）；p0 成功留 lastRoundOk>0。
class _OneFailedClient extends _SlowOkClient {
  _OneFailedClient({required super.delay});

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    calls++;
    await Future<void>.delayed(delay);
    if (photoId == 'p1') throw StateError('模拟处理失败');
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

/// LocalEnrichSession 的 runner 替身：不触盘、恒返一个失败 id。
/// 两个 sqlite3 内存句柄显式保存并关闭（测试卫生）。
class _SessionFixture {
  _SessionFixture() {
    _tagDb = sqlite3.sqlite3.openInMemory();
    _vecDb = sqlite3.sqlite3.openInMemory();
    addTearDown(() {
      _tagDb.close();
      _vecDb.close();
    });
  }

  late final sqlite3.Database _tagDb;
  late final sqlite3.Database _vecDb;
  int gateCalls = 0;
  late final _SessionRunner runner = _SessionRunner(
    PhotoTagDao(_tagDb),
    VecStore(_vecDb, table: 'visual_vec'),
  );
}

class _SessionRunner extends LocalEnrichRunner {
  _SessionRunner(PhotoTagDao tags, VecStore vecs)
      : super(
          embedder: _NoopEmbed(),
          photoTagDao: tags,
          visualVecStore: vecs,
        );

  int calls = 0;

  @override
  Future<LocalEnrichResult> enrichOne({
    required String photoId,
    required String imagePath,
    int? width,
    int? height,
  }) async {
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return const LocalEnrichResult(partial: ['vis:模拟失败']);
  }
}

class _NoopEmbed extends EggVisionEmbed {
  _NoopEmbed() : super(visionModelPath: '', textModelPath: '');

  @override
  Future<Float32List> embed(String imagePath) async => Float32List(768);
}
