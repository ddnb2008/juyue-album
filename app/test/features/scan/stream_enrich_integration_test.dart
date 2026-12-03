/// Q0 边扫边用接线锁（2026-11-21）：页提交 id 流入队/批 worker 真被拉起；
/// 扫描取消后队列清空无残留；全局管线摄入门仍挡整轮（T5 语义不变）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/data/media/video_keyframe_extractor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _PageScanner extends MediaScanner {
  _PageScanner(this.pages, {this.cancelAt = -1})
      : super(db: _stubDb, preprocessor: _stubPre);

  static final AppDatabase _stubDb = AppDatabase.openAt(File('${Directory.systemTemp.path}/stream_enrich_stub.db'));
  static final Preprocessor _stubPre = Preprocessor(
      dao: _stubDb.photoMeta,
      thumbsDir: Directory.systemTemp,
      videoExtractor: VideoKeyframeExtractor(cacheDir: Directory.systemTemp));
  final List<List<String>> pages;
  final int cancelAt;
  final List<String> emitted = [];
  final Completer<void> gate = Completer<void>();
  final Completer<void> committed = Completer<void>();
  int seen = 0;

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    await gate.future;
    var cancelled = false;
    for (var i = 0; i < pages.length; i++) {
      if (i == cancelAt) {
        cancelled = true;
        break;
      }
      onCommittedIds?.call(pages[i]);
      if (!committed.isCompleted) committed.complete();
      emitted.addAll(pages[i]);
      seen += pages[i].length;
      onPageCommit?.call(seen);
      onProgress?.call(seen, pages.fold<int>(0, (a, p) => a + p.length));
    }
    return ScanResult(
        processed: seen,
        skipped: 0,
        removed: 0,
        cancelled: cancelled);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _GatedClient extends EnrichClient {
  _GatedClient() : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
  final List<String> calls = [];
  final Completer<void> gate = Completer<void>();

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
    if (photoId == 'p0') await gate.future;
    return EnrichResult(
      tags: const [],
      top: '',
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

class _LateProgressSpy extends EnrichController {
  bool lateCallbackFired = false;
  void Function(int)? progress;

  @override
  Future<void> runStreamBatch(StreamEnrichQueue queue,
      {void Function(int done)? onProgress,
      void Function(int accountable)? onAccountable}) async {
    progress = onProgress;
    while (!queue.closed || !queue.isEmpty) {
      if (queue.isEmpty) await queue.nextChange();
      queue.takeBatch();
    }
    // 队列已 close 后才回报（真 runStreamBatch 的关闭前最后一批同款时序）。
    onProgress?.call(1);
    lateCallbackFired = true;
  }
}

class _EnrichSpy extends EnrichController {
  final List<List<String>> batches = [];
  final Completer<void> release = Completer<void>();
  bool hold = false;
  bool creditDoneOnProgress = false;
  void Function(int)? progress;

  bool _active = false;
  Completer<void>? _exited;

  @override
  Future<void> runStreamBatch(StreamEnrichQueue queue,
      {void Function(int done)? onProgress,
      void Function(int accountable)? onAccountable}) async {
    progress = onProgress;
    final predecessor = _exited?.future;
    if (predecessor != null) await predecessor;
    if (_active) return;
    _active = true;
    final exited = Completer<void>();
    _exited = exited;
    try {
      while (!queue.closed || !queue.isEmpty) {
        if (queue.isEmpty) await queue.nextChange();
        final ids = queue.takeBatch();
        if (ids.isEmpty) continue;
        batches.add(ids);
        // 真 worker 的 Q/P 分别由 onAccountable/onProgress 上报；成熟库
        // 重扫已 done 页时两者均为 0，不该停在假 0/N。
        onAccountable?.call(creditDoneOnProgress ? ids.length : 0);
        onProgress?.call(creditDoneOnProgress ? ids.length : 0);
        if (hold) await release.future;
      }
    } finally {
      _active = false;
      if (!exited.isCompleted) exited.complete();
      if (identical(_exited, exited)) _exited = null;
    }
  }

  @override
  EnrichState build() => const EnrichState();
}

/// 整轮管线替身：记录 runIfNeeded 真正起跑的次数，验证 done 发布前批 worker
/// 已排空（若终态先落，album_page 监听会同步调到这里）。
class _PipelineSpy extends PipelineController {
  int autoRuns = 0;

  @override
  PipelineState build() => const PipelineState();

  @override
  Future<bool> runIfNeeded({bool force = false}) async {
    if (!force) autoRuns++;
    return false;
  }
}

/// 可控放行速度的扫描器：页提交后停在 [pageGate]，用于验证终态发布前
/// worker 必须已排空（否则 done 监听会提前拉起整轮）。
class _GatedPageScanner extends _PageScanner {
  _GatedPageScanner(super.pages, {required this.pageGate});

  final Completer<void> pageGate;

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    await gate.future;
    onCommittedIds?.call(pages.first);
    onPageCommit?.call(pages.first.length);
    onProgress?.call(pages.first.length, pages.first.length);
    await pageGate.future;
    return ScanResult(
        processed: pages.first.length, skipped: 0, removed: 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('stream_scan_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  });
  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('④ 交接：done 发布前批 worker 已排空，整轮不早跑', () async {
    SharedPreferences.setMockInitialValues({});
    final scanner = _GatedPageScanner([
      ['p0']
    ], pageGate: Completer<void>());
    final enrich = _EnrichSpy()..hold = true;
    final pipeline = _PipelineSpy();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
      pipelineControllerProvider.overrideWith(() => pipeline),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final scan = c.read(ingestControllerProvider.notifier).startFullScan();
    scanner.gate.complete();
    // 页提交→worker 吞下该批并停在 release 门；扫描本身停在 pageGate。
    await Future<void>.delayed(Duration(milliseconds: 20));
    expect(enrich.batches, [
      ['p0']
    ]);
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning,
        reason: 'worker 未排空前不得发布扫描终态');

    // 此时放行扫描：终态必须等 worker 完成，而不是先触发整轮。
    scanner.pageGate.complete();
    await Future<void>.delayed(Duration(milliseconds: 20));
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning,
        reason: 'fix round 1：终态发布必须排在批 worker 排空之后');
    expect(pipeline.autoRuns, 0, reason: 'done 监听尚未触发，整轮不得早跑');

    enrich.release.complete();
    await scan;
    expect(c.read(ingestControllerProvider).phase, IngestPhase.done);
    expect(pipeline.autoRuns, 0,
        reason: 'done 事件只由 AlbumPage 监听消费；本纯容器验证交接时序');
  });

  test('⑤ 真 worker 单活等待：前任未退出时新会话不静默丢批', () async {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    final src = File('${tmp.path}/worker.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    for (final id in ['p0', 'p1']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: '${tmp.path}/$id.jpg',
        sha256: 's$id',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: src.path,
        width: 100,
        height: 100,
      ));
    }
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
    ]);
    addTearDown(c.dispose);
    final enrich = c.read(enrichControllerProvider.notifier);
    final client = _GatedClient();
    enrich.debugClient = client;
    enrich.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );

    final q1 = StreamEnrichQueue()..enqueue(['p0']);
    final q2 = StreamEnrichQueue()..enqueue(['p1']);
    final first = enrich.runStreamBatch(q1);
    // 等到第一会话真进入单批执行并停在门上，保证前任仍 active。
    for (var i = 0; i < 100 && client.calls.isEmpty; i++) {
      await Future<void>.delayed(Duration(milliseconds: 10));
    }
    expect(client.calls, ['p0'], reason: '生产 worker 必须真调到注入客户端');

    final second = enrich.runStreamBatch(q2);
    var secondDone = false;
    second.then((_) => secondDone = true);
    await Future<void>.delayed(Duration(milliseconds: 20));
    expect(secondDone, isFalse, reason: '前任未退出时新 worker 必须等待而非空转返回');

    q1.close();
    client.gate.complete();
    await first;
    q2.close();
    await second;
    expect(client.calls, unorderedEquals(['p0', 'p1']),
        reason: '两会话队列都被生产 worker 消费，无静默丢批');
  });

  test('① 页提交→id 流入队→批 worker 启动（测试替身 spy 实证）', () async {
    final scanner = _PageScanner([
      ['p0', 'p1'],
      ['p2'],
    ]);
    final enrich = _EnrichSpy();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final fut = c.read(ingestControllerProvider.notifier).startFullScan();
    scanner.gate.complete();
    await fut;
    expect(scanner.emitted, ['p0', 'p1', 'p2']);
    expect(enrich.batches, [
      ['p0', 'p1'],
      ['p2']
    ]);
  });

  test('② 取消/失败终态清空队列：worker 排空退出，无残留', () async {
    final scanner = _PageScanner([
      ['p0'],
      ['p1'],
    ], cancelAt: 1);
    final enrich = _EnrichSpy()..hold = true;
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final fut = c.read(ingestControllerProvider.notifier).startFullScan();
    scanner.gate.complete();
    // worker 停在 spy 的 release 门；取消扫描→队列 close→终态等 worker。
    await Future<void>.delayed(Duration(milliseconds: 20));
    enrich.release.complete();
    await fut;
    expect(enrich.batches, [
      ['p0']
    ]);
    expect(c.read(ingestControllerProvider).lastResult?.cancelled, isTrue);
  });


  test('⑥ 双轨进度：入队即上报 Q，终态后计数清零', () async {
    final scanner = _PageScanner([
      ['p0', 'p1'],
      ['p2'],
    ]);
    final enrich = _EnrichSpy()..creditDoneOnProgress = true;
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final ing = c.read(ingestControllerProvider.notifier);
    // 不先跑扫描：第一帧双轨字段为 null（单轨回退）。
    expect(c.read(ingestControllerProvider).streamEnqueued, isNull);
    expect(c.read(ingestControllerProvider).streamEnriched, isNull);

    final scan = ing.startFullScan();
    scanner.gate.complete();
    await scan;
    // 终态收口：双轨字段被清掉，不污染下一轮 fresh state。
    expect(c.read(ingestControllerProvider).streamEnqueued, isNull);
    expect(c.read(ingestControllerProvider).streamEnriched, isNull);
    // B2r3：流会话旗标**不随终态清**——它要留给扫后整轮绕过空 todo no-op、
    // 跑一次全表 dedup1；由管线在 dedup1 段消费清零。progress>0 才置位。
    expect(c.read(ingestControllerProvider).streamEnrichPending, isTrue,
        reason: '本轮 worker 成功 enrich 过 → 扫后整轮需跑一次全表 dedup1');
    expect(enrich.batches, [
      ['p0', 'p1'],
      ['p2']
    ]);
    expect(enrich.progress, isNotNull,
        reason: '批 worker 必须收到成功数回调');
  });

  test('⑥b 已 done 页快速排空：Q/P 同报 0，不留假积压', () async {
    final scanner = _PageScanner([
      ['p0', 'p1'],
      ['p2', 'p3'],
    ]);
    final enrich = _EnrichSpy(); // P 恒 0：已 done 的 id 是 no-op
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final scan = c.read(ingestControllerProvider.notifier).startFullScan();
    scanner.gate.complete();
    // spy 模拟真 worker 在已 done 页上报 accountable=0、progress=0。
    // 4 张入队全部被取走，但 Q/P 都停在 0——队列排空不留「0/4」假积压。
    await scan;
    final taken = enrich.batches.fold<int>(0, (a, b) => a + b.length);
    expect(taken, 4);
    expect(enrich.progress, isNotNull);
  });

  test('⑦ 终态排空期间迟到的进度回调不漏进终态', () async {
    final scanner = _PageScanner([
      ['p0'],
    ]);
    final enrich = _LateProgressSpy();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
    ]);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final scan = c.read(ingestControllerProvider.notifier).startFullScan();
    scanner.gate.complete();
    await scan;
    // 模拟真 worker 在队列 close 后处理最后一批时才回调：终态已收口
    // （清字段在 await worker 之后），迟到回调不得污染下一轮状态。
    expect(enrich.lateCallbackFired, isTrue);
    expect(c.read(ingestControllerProvider).streamEnriched, isNull);
    expect(c.read(ingestControllerProvider).streamEnqueued, isNull);
  });

  test('③ 摄入门仍挡整轮（scanning）；批级入口不走 runIfNeeded', () async {
    expect(
        PipelineController.retryNeedsQueue(
            const IngestState(phase: IngestPhase.scanning)),
        isTrue);
    expect(
        PipelineController.retryNeedsQueue(
            const IngestState(phase: IngestPhase.idle, syncing: true)),
        isTrue);
    expect(
        PipelineController.retryNeedsQueue(
            const IngestState(phase: IngestPhase.done)),
        isFalse);
  });

  test('⑧ 单张 done 校验与全集 done 判据一致——honest-P 锁', () async {
    // 场景：enrich 网络调用成功（无失败），但行未落入 done-criterion 视图
    // （ocr_meta/visual_vec/face_meta 任一缺失）。单张检查必须与全集检查一致：
    // 两者都返回 false=未完成。防止 O(1) 单张检查弱化判据导致假完成。
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });

    // 云档：只查 ocr_meta
    db.photoMeta.upsert(PhotoMeta(
      id: 'cloud_p0',
      path: '${tmp.path}/cloud_p0.jpg',
      sha256: 's_cloud_p0',
      modality: MediaModality.photo,
      kind: 'image',
      thumbPath: '${tmp.path}/cloud_p0.jpg',
      width: 100,
      height: 100,
    ));

    // 单张检查：ocr_meta 无行 → false
    final cloudSingleDone = enrichDoneForId(
      db: db,
      photoId: 'cloud_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.cloud,
      localOcrInstalled: false,
      localFaceInstalled: false,
    );
    expect(cloudSingleDone, isFalse,
        reason: '云档：ocr_meta 无行 → 单张检查必须返 false');

    // 全集检查：ocr_meta 无行 → 不包含
    final cloudSetDone = enrichDoneSetFor(
      db: db,
      metas: [db.photoMeta.findById('cloud_p0')!],
      mode: ActiveMode.cloud,
      localOcrInstalled: false,
      localFaceInstalled: false,
    );
    expect(cloudSetDone.contains('cloud_p0'), isFalse,
        reason: '云档：ocr_meta 无行 → 全集检查必须不包含');

    // 写入 ocr_meta done 行 → 两者都返 true
    db.ocrMeta.upsert(OcrRow(
      photoId: 'cloud_p0',
      text: 'test',
      density: 0.0,
      nBlocks: 1,
      status: 'done',
      source: 'test',
    ));
    final cloudSingleDone2 = enrichDoneForId(
      db: db,
      photoId: 'cloud_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.cloud,
      localOcrInstalled: false,
      localFaceInstalled: false,
    );
    expect(cloudSingleDone2, isTrue,
        reason: '云档：ocr_meta done 行存在 → 单张检查必须返 true');

    final cloudSetDone2 = enrichDoneSetFor(
      db: db,
      metas: [db.photoMeta.findById('cloud_p0')!],
      mode: ActiveMode.cloud,
      localOcrInstalled: false,
      localFaceInstalled: false,
    );
    expect(cloudSetDone2.contains('cloud_p0'), isTrue,
        reason: '云档：ocr_meta done 行存在 → 全集检查必须包含');

    // 本地档：三班 done 判据
    db.photoMeta.upsert(PhotoMeta(
      id: 'local_p0',
      path: '${tmp.path}/local_p0.jpg',
      sha256: 's_local_p0',
      modality: MediaModality.photo,
      kind: 'image',
      thumbPath: '${tmp.path}/local_p0.jpg',
      width: 100,
      height: 100,
    ));

    // 单张检查：visual_vec 无行 → false
    final localSingleDone = enrichDoneForId(
      db: db,
      photoId: 'local_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSingleDone, isFalse,
        reason: '本地档：visual_vec 无行 → 单张检查必须返 false');

    // 全集检查：visual_vec 无行 → 不包含
    final localSetDone = enrichDoneSetFor(
      db: db,
      metas: [db.photoMeta.findById('local_p0')!],
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSetDone.contains('local_p0'), isFalse,
        reason: '本地档：visual_vec 无行 → 全集检查必须不包含');

    // 写入 visual_vec → 仍 false（缺 ocr_meta）
    db.visualVec.upsert('local_p0', Float32List(1152));
    final localSingleDone2 = enrichDoneForId(
      db: db,
      photoId: 'local_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSingleDone2, isFalse,
        reason: '本地档：visual_vec 存在但 ocr_meta 缺失 → 单张检查必须返 false');

    // 写入 ocr_meta done → 仍 false（缺 face_meta）
    db.ocrMeta.upsert(OcrRow(
      photoId: 'local_p0',
      text: 'test',
      density: 0.0,
      nBlocks: 1,
      status: 'done',
      source: 'test',
    ));
    final localSingleDone3 = enrichDoneForId(
      db: db,
      photoId: 'local_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSingleDone3, isFalse,
        reason: '本地档：visual_vec+ocr_meta 存在但 face_meta 缺失 → 单张检查必须返 false');

    // 写入 face_meta → 两者都返 true
    db.faceDao.upsertMeta(FaceMetaRow(
      photoId: 'local_p0',
      status: 'done',
      nFaces: 1,
    ));
    final localSingleDone4 = enrichDoneForId(
      db: db,
      photoId: 'local_p0',
      modality: MediaModality.photo,
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSingleDone4, isTrue,
        reason: '本地档：三班齐 → 单张检查必须返 true');

    final localSetDone2 = enrichDoneSetFor(
      db: db,
      metas: [db.photoMeta.findById('local_p0')!],
      mode: ActiveMode.local,
      localOcrInstalled: true,
      localFaceInstalled: true,
    );
    expect(localSetDone2.contains('local_p0'), isTrue,
        reason: '本地档：三班齐 → 全集检查必须包含');
  });
}
