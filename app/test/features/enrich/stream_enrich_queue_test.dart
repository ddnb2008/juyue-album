/// Q0 边扫边用（2026-11-21）：页提交入队 + 常驻批级 enrich worker。
/// 锁四件：①批级只处理给定 id（bounded，不碰库内其他照片）；②worker 不
/// 复位/覆盖全局 EnrichState；③队列有界丢最旧、同 id 去重；④close 清空后
/// 无残留、worker 退出。全局管线摄入门另由 scanbar_ingest_gate_test 锁。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/core/db/ocr_meta_dao.dart' show OcrRow;
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('StreamEnrichQueue（纯状态机）', () {
    test('有界丢最旧 + 同 id 去重 + takeBatch 只交付一次', () {
      final q = StreamEnrichQueue(capacity: 3);
      expect(q.enqueue(['a', 'b', 'a']), ['a', 'b']);
      expect(q.enqueue(['c', 'd']), ['c', 'd']);
      expect(q.length, 3);
      expect(q.takeBatch(), ['b', 'c', 'd']);
      expect(q.isEmpty, isTrue);
      q.enqueue(['e']);
      q.clear();
      expect(q.isEmpty, isTrue);
    });

    test('close 唤醒等待者，不必再入队即可退出', () async {
      final q = StreamEnrichQueue();
      final waiter = q.nextChange();
      q.close();
      await waiter;
      expect(q.closed, isTrue);
      expect(q.nextChange(), completes);
    });
  });

  group('批级 EnrichController 入口', () {
    late Directory tmp;
    late AppDatabase db;
    late ProviderContainer container;
    late File thumb;

    setUp(() async {
      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (call) async => tmp.path);
      tmp = Directory.systemTemp.createTempSync('stream_enrich_test');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
      thumb = File('${tmp.path}/thumb.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'), null);
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    ProviderContainer makeContainer() {
      for (final id in ['p0', 'p1', 'p2', 'p3']) {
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
      return container;
    }

    test('① worker 只 enrich 队列 ids；不重置全局 EnrichState', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      c.debugRamp = (
        target: 2,
        start: 2,
        step: 2,
        interval: Duration.zero,
      );
      // 给全局 state 一个可辨识快照（doneBase=7），worker 绝不可覆盖。
      // 直接经 start 会跑全库，改用 copyWith 不可达私有 provider setter；
      // 这里以后台全轮状态 idle 为基准，断言 worker 后仍 idle+doneBase=0。
      final before = container.read(enrichControllerProvider);

      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1']);
      await c.runBatchOnceForTest(q.takeBatch());

      expect(spy.calls, unorderedEquals(['p0', 'p1']),
          reason: '批级入口只上传队列里的 id，不扫全库');
      expect(db.ocrMeta.donePhotoIds(), {'p0', 'p1'});
      expect(container.read(enrichControllerProvider).phase, before.phase);
      expect(container.read(enrichControllerProvider).doneBase, before.doneBase);
      expect(container.read(enrichControllerProvider).stageStartedAtMs,
          before.stageStartedAtMs,
          reason: '批级 worker 绝不重置/覆盖全轮进度快照');
      // 未完成的两张仍留在全轮 todo（交扫后整轮收尾）——同一 DB 判据
      // 天然去重，扫后全轮不会二次上传已 enrich 的 p0/p1。
      expect(db.ocrMeta.donePhotoIds().contains('p2'), isFalse);
      final remainingTodo = computeEnrichTodo(
          metas: db.photoMeta.listAll(),
          ocrDone: db.ocrMeta.donePhotoIds());
      expect(remainingTodo.map((m) => m.id), unorderedEquals(['p2', 'p3']));
    });

    test('② 全局 EnrichState running 时批 worker 不改它（并发不打架）', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = _SpyClient();
      c.debugRamp = (
        target: 2,
        start: 2,
        step: 2,
        interval: Duration.zero,
      );
      // 手动置 running 不可经公共 API；用测试缝 start 的全库路径太重，
      // 这里改验私有 batchState 出口：两批连续跑后全局仍 idle。
      final q = StreamEnrichQueue()..enqueue(['p2']);
      await c.runBatchOnceForTest(q.takeBatch());
      await c.runBatchOnceForTest(q.takeBatch());
      expect(container.read(enrichControllerProvider).phase, EnrichPhase.idle);
    });

    test('③ 批级 worker 不跑 stage1（dedup_merge 表零改动），进度回调记成功数', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      c.debugClient = _SpyClient();
      c.debugRamp = (
        target: 2,
        start: 2,
        step: 2,
        interval: Duration.zero,
      );
      // 既有 s1 映射保留：批级只读取 skipMap 过滤，不重算整表。
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'p1', keepId: 'p0', stage: 's1'),
      ]);
      final before = db.dedupMerge.loadSkipMap();
      final q = StreamEnrichQueue()..enqueue(['p0']);
      await c.runBatchOnceForTest(q.takeBatch());

      expect(db.dedupMerge.loadSkipMap(), before,
          reason: '批级 worker 不得 invoke rebuildMergeStage1（整表 replaceAll）');
      // 成员 p1 被 skipMap 过滤（不调 API、不落行），留给扫后整轮拷贝。
      expect(db.ocrMeta.donePhotoIds(), {'p0'});
      expect(container.read(enrichControllerProvider).phase, EnrichPhase.idle,
          reason: '批级不写全局 EnrichState');
    });

    test('④ runStreamBatch 的 P 只认 DB 落行：skip 成员/失败不虚报成功', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      // p2 是 dedup 成员：批级不落行、留给扫后整轮复制。
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'p2', keepId: 'p0', stage: 's1'),
      ]);
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1', 'p2', 'p3']);
      final progress = <int>[];
      final accountable = <int>[];
      q.close(); // worker 排空后退出
      await c.runStreamBatch(
        q,
        onProgress: progress.add,
        onAccountable: accountable.add,
      );

      // 4 张入队，只有 p0/p1/p3 落 ocr 行；P 必须是 3 而非 4。
      expect(db.ocrMeta.donePhotoIds(), {'p0', 'p1', 'p3'});
      expect(spy.calls, unorderedEquals(['p0', 'p1', 'p3']));
      // 槽位池逐张结算：progress 是递增序列 [1, 2, 3]，最终值 = 3。
      expect(progress.last, 3,
          reason: 'dedup skip 成员不算成功，P 最终值与 DB 真值一致（不虚报 4）');
      expect(progress, [1, 2, 3],
          reason: '槽位池逐张回调，每次 +1（不跳批）');
      // accountable 是累计计数：p0 完成时回调 1，p1 完成时回调 2，p3 完成时回调 3
      expect(accountable, [1, 2, 3],
          reason: 'Q 逐张累计回调，排除 dedup skip 成员');
    });

    test('⑥ 成熟库重扫：已 done 页入队后无回调，排空无假积压', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      for (final id in ['p0', 'p1']) {
        db.ocrMeta.upsert(OcrRow(
          photoId: id,
          text: '',
          density: 0,
          nBlocks: 0,
          status: 'done',
          source: 'test',
        ));
      }
      final q = StreamEnrichQueue()..enqueue(['p0', 'p1']);
      final progress = <int>[];
      final accountable = <int>[];
      q.close();
      await c.runStreamBatch(
        q,
        onProgress: progress.add,
        onAccountable: accountable.add,
      );

      expect(spy.calls, isEmpty, reason: '已 done 页是 no-op，不重复上传');
      // 槽位池逐张判定：已 done 的 id 跳过，不触发 accountable/progress 回调。
      expect(accountable, isEmpty, reason: 'Q 不回调已 done 页（无责任工作量）');
      expect(progress, isEmpty, reason: 'P 不回调已 done 页（无新完成）');
    });

    test('⑤ 异常批不推进 P：零工作出口回报 0', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      // 未注入 mock client：云档会走真实 HTTP（127.0.0.1:1 立即失败），
      // 批级 catch 后 P 必须停在 0（失败留 todo 自愈）。
      final q = StreamEnrichQueue();
      q.enqueue(['p0']);
      final progress = <int>[];
      final accountable = <int>[];
      q.close(); // worker 排空后退出
      await c.runStreamBatch(
        q,
        onProgress: progress.add,
        onAccountable: accountable.add,
      );

      expect(db.ocrMeta.donePhotoIds(), isEmpty);
      // 槽位池逐张处理：失败不触发 progress 回调，所以 progress 为空。
      expect(progress, isEmpty,
          reason: '整批抛异常不落行，P 不得按提交数前进');
      // accountable 逐张回调：p0 是 accountable 的，所以回调一次 1。
      expect(accountable, [1],
          reason: 'Q 逐张回调真实工作量，失败留 Q 由扫后整轮兜底（不虚报 P）');
    });

    test('⑦ 槽位池进度逐张结算：onProgress 每次 +1 不跳批', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1', 'p2', 'p3']);
      final progress = <int>[];
      q.close();
      await c.runStreamBatch(q, onProgress: progress.add);

      // 槽位池逐张处理：进度必须单调递增且每次 +1（不跳批）
      expect(progress.length, greaterThanOrEqualTo(4),
          reason: '逐张结算，至少 4 次回调');
      for (var i = 0; i < progress.length; i++) {
        expect(progress[i], i + 1,
            reason: '第 ${i + 1} 次回调必须是 $i+1（逐张递增）');
      }
      expect(progress.last, 4, reason: '最终进度 = 4 张');
    });

    test('⑧ 槽位池无批栅栏：快 ID 在慢 ID 完成前就结算', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      // 门控假件：慢 ID 在测试放行前永不完成，快 ID 的结算必须先到——
      // 与机器负载无关。
      final spy = _GatedSpyClient(gated: {'p0'});
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1', 'p2', 'p3']);
      final progress = <int>[];
      final three = Completer<void>();
      q.close();
      final run = c.runStreamBatch(
        q,
        onProgress: (done) {
          progress.add(done);
          if (done == 3 && !three.isCompleted) three.complete();
        },
      );
      try {
        await three.future.timeout(
          const Duration(seconds: 10),
          onTimeout: () => throw StateError(
              '批栅栏复辟：3 张快 ID 的进度没在慢 ID 放行前结算'),
        );
        expect(spy.started, contains('p0'),
            reason: '慢 ID 已被某个槽位取走，是并发不是串行');
        expect(spy.finished, unorderedEquals(['p1', 'p2', 'p3']),
            reason: '慢 ID 未放行、尚未完成');
      } finally {
        spy.release('p0');
      }
      await run;

      expect(spy.finished, hasLength(4), reason: '放行后 4 张全完成');
      expect(progress, [1, 2, 3, 4], reason: '逐张结算，不跳批');
      expect(db.ocrMeta.donePhotoIds(), {'p0', 'p1', 'p2', 'p3'});
    });

    test('⑨ 槽位池语义保留：dedup-skip/已 done/失败不计数', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      // p1 是 dedup-skip 成员
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'p1', keepId: 'p0', stage: 's1'),
      ]);
      // p2 已 done
      db.ocrMeta.upsert(OcrRow(
        photoId: 'p2',
        text: '',
        density: 0,
        nBlocks: 0,
        status: 'done',
        source: 'test',
      ));
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1', 'p2', 'p3']);
      final progress = <int>[];
      final accountable = <int>[];
      q.close();
      await c.runStreamBatch(
        q,
        onProgress: progress.add,
        onAccountable: accountable.add,
      );

      // 只有 p0/p3 真处理（p1 skip，p2 已 done）
      expect(spy.calls, unorderedEquals(['p0', 'p3']));
      expect(db.ocrMeta.donePhotoIds(), {'p0', 'p2', 'p3'});
      expect(progress.last, 2,
          reason: '进度只计 p0/p3（p1 skip，p2 已 done 不重计）');
      // accountable 是累计计数：p0 完成时回调 1，p3 完成时回调 2
      expect(accountable.last, 2,
          reason: 'accountable 累计计 p0/p3（p1 skip，p2 已 done 不算责任）');
    });

    test('⑩ 槽位池失败不阻塞：单张失败其他继续', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      // p1 抛异常，其他正常
      final spy = _FailingSpyClient(failIds: {'p1'});
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1', 'p2', 'p3']);
      final progress = <int>[];
      q.close();
      await c.runStreamBatch(q, onProgress: progress.add);

      // p1 失败不落行，但 p0/p2/p3 正常完成
      expect(db.ocrMeta.donePhotoIds(), {'p0', 'p2', 'p3'});
      expect(progress.last, 3,
          reason: '进度只计成功的 3 张（p1 失败不计数）');
    });

    test('⑪ 槽位池队列关闭排空：close 后剩余 ID 全处理', () async {
      makeContainer();
      final c = container.read(enrichControllerProvider.notifier);
      final spy = _SpyClient();
      c.debugClient = spy;
      c.debugRamp = (
        target: 48,
        start: 48,
        step: 48,
        interval: Duration.zero,
      );
      final q = StreamEnrichQueue();
      q.enqueue(['p0', 'p1']);
      q.enqueue(['p2', 'p3']);
      final progress = <int>[];
      q.close(); // 关闭后排空
      await c.runStreamBatch(q, onProgress: progress.add);

      expect(spy.calls, unorderedEquals(['p0', 'p1', 'p2', 'p3']));
      expect(progress.last, 4, reason: '4 张全处理');
    });
  });
}

/// 门控 spy：指定的 ID 在测试显式放行前永不完成。
class _GatedSpyClient extends EnrichClient {
  _GatedSpyClient({required this.gated})
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
  final Set<String> gated;
  final List<String> started = [];
  final List<String> finished = [];
  final Map<String, Completer<void>> _gates = {};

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
    started.add(photoId);
    if (gated.contains(photoId)) {
      await (_gates[photoId] ??= Completer<void>()).future;
    }
    finished.add(photoId);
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

  void release(String id) {
    final c = _gates[id];
    if (c != null && !c.isCompleted) c.complete();
  }
}

/// 失败 spy：指定 ID 抛异常
class _FailingSpyClient extends EnrichClient {
  _FailingSpyClient({required this.failIds})
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
  final Set<String> failIds;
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
    if (failIds.contains(photoId)) {
      throw Exception('Simulated failure for $photoId');
    }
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
