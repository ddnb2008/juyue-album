/// Wave1 T1：forceAbsent 枚举可信度 / 用户隐藏墓碑 / H2×H3 联合契约。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart' show testPhotoMeta;
import '../../helpers/ui_kit.dart' show scanContainer;

const _scanFlag = 'scan_in_progress';
const _permissionsChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');
const _photoChannel = MethodChannel('com.fluttercandies/photo_manager');

/// 平台通道只提供枚举三件套；任何原图读取都以空响应促使 preprocessor 跳过，
/// 保证断言只针对 markAbsent，而不是把测试变成平台通道烟雾测试。
class PhotoChannelProbe {
  int countReads = 0;
  int enumerationPasses = 0;
  int pageCalls = 0;
}

PhotoChannelProbe installPhotoChannel({
  required int reportedCount,
  required List<Map<String, Object?>> pageZero,
  List<List<Map<String, Object?>>>? pages,
  bool duplicateId = false,
  bool emptyAlbums = false,
  int? globalCount,
  List<int>? countSequence,
  List<List<List<Map<String, Object?>>>>? passSequences,
}) {
  final probe = PhotoChannelProbe();
  int currentCount() => countSequence == null
      ? reportedCount
      : countSequence[probe.countReads.clamp(0, countSequence.length - 1)];
  int currentPass() => probe.enumerationPasses == 0
      ? 0
      : probe.enumerationPasses - 1; // 每调用一次 getAssetPathList 即新一趟枚举
  TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_photoChannel, (call) async {
    switch (call.method) {
      case 'getAssetPathList':
        probe.enumerationPasses++;
        probe.pageCalls = 0;
        return <String, Object?>{
          'data': emptyAlbums
              ? <Map<String, Object?>>[]
              : [
                  <String, Object?>{
                    'id': 'ALL',
                    'name': '全部',
                    'isAll': true,
                    'assetCount': currentCount(),
                  }
                ],
        };
      case 'getAssetCount':
        final n = globalCount ?? currentCount();
        probe.countReads++;
        return n;
      case 'getAssetCountFromPath':
        final n = currentCount();
        probe.countReads++;
        return n;
      case 'getAssetListPaged':
        final sequence = passSequences == null
            ? (pages ?? [pageZero])
            : passSequences[currentPass().clamp(0, passSequences.length - 1)];
        final index = probe.pageCalls++;
        var data = index < sequence.length
            ? sequence[index]
            : <Map<String, Object?>>[];
        if (duplicateId && data.isNotEmpty) {
          data = [data.first, data.first];
        }
        return <String, Object?>{'data': data};
      case 'fetchEntityProperties':
        return <String, Object?>{'id': call.arguments['id']};
      case 'getFullFile':
      case 'getOriginBytes':
      case 'getThumb':
        return null;
      default:
        return null;
    }
  });
  return probe;
}

Map<String, Object?> assetMap(String id) => <String, Object?>{
      'id': id,
      'type': 1,
      'width': 1,
      'height': 1,
      'duration': 0,
      'orientation': 0,
    };

/// 实际生产 MediaScanner：只更换 preprocessor 为「全部跳过」的替身，
/// 分页枚举与可信度判定皆走真身平台通道。
class _ProductionSourceScanner extends MediaScanner {
  _ProductionSourceScanner(AppDatabase db)
      : super(db: db, preprocessor: _SkippingPreprocessor(db));
}

class _SkippingPreprocessor extends Preprocessor {
  _SkippingPreprocessor(AppDatabase db)
      : super(
            dao: db.photoMeta,
            thumbsDir: _mkThumbs());

  static Directory _mkThumbs() {
    final d = Directory.systemTemp.createTempSync('w1t1_thumbs');
    addTearDown(() => d.deleteSync(recursive: true));
    return d;
  }

  @override
  Future<PhotoMeta> process(AssetEntity asset) async => throw StateError('跳过');

  @override
  Future<PhotoMeta> processVideo(AssetEntity asset) async =>
      throw StateError('跳过');
}

/// 增量扫描替身：store 集合固定，revive/tombstone 仍走真 DAO。
class _StoreScanner implements MediaScanner {
  _StoreScanner(this.storeIds, this.db, {this.trustVerdict = true});

  final Set<String> storeIds;
  @override
  final AppDatabase db;
  final bool trustVerdict;
  int reviveCalls = 0;
  int tombstoneCalls = 0;
  final List<String> synced = [];

  @override
  bool enumerationTrustworthy(Iterable<String> seen) => trustVerdict;

  @override
  Future<(Set<String>, Set<String>, Set<String>)>
      diffAgainstStoreWithIds() async {
    final dbIds = db.photoMeta.allIds();
    return (
      storeIds.difference(dbIds),
      dbIds.difference(storeIds),
      storeIds,
    );
  }

  @override
  int reviveMissing(Iterable<String> ids) {
    reviveCalls++;
    return db.photoMeta.revive(ids);
  }

  @override
  int tombstoneMissing(Iterable<String> ids) {
    tombstoneCalls++;
    return db.photoMeta.tombstoneMissing(ids);
  }

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    synced.addAll(ids);
    return ids.length;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 模拟漏实现可信度契约的 scanner：禁止把 NoSuchMethodError 当可信。
class _MissingTrustScanner extends _StoreScanner {
  _MissingTrustScanner(super.storeIds, super.db);

  @override
  bool enumerationTrustworthy(Iterable<String> seen) =>
      throw NoSuchMethodError.withInvocation(this, Invocation.method(#enumerationTrustworthy, [seen]));
}

/// 生产控制器映射用：返回残缺枚举结果，断言 phase/error/lastResult 全链。
class _PartialResultScanner implements MediaScanner {
  _PartialResultScanner({
    this.result = const ScanResult(
      processed: 1,
      skipped: 0,
      removed: 0,
      partialEnumeration: true,
    ),
    this.fused = false,
  });

  final ScanResult result;
  final bool fused;
  int fullScanCalls = 0;
  int forceAbsentCalls = 0;
  late ScanResult lastResult;

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    fullScanCalls++;
    if (forceAbsent) forceAbsentCalls++;
    return lastResult = fused
        ? ScanResult(
            processed: result.processed,
            skipped: result.skipped,
            removed: result.removed,
            cancelled: result.cancelled,
            fused: true,
            fusedMissingCount: result.fusedMissingCount,
            partialEnumeration: result.partialEnumeration,
            cancelCause: result.cancelCause,
          )
        : result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 枚举不可信时用固定 ScanResult 驱动控制器，避免 widget 层真起扫描。
class _RecordingIngest extends IngestController {
  _RecordingIngest(this.initial);

  final IngestState initial;
  final List<bool> forceAbsentCalls = [];

  @override
  IngestState build() => initial;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {
    forceAbsentCalls.add(forceAbsent);
  }
}

/// H3 门：记录 enrich 是否被自动调用（与既有 gate 测试同型）。
class _EnrichStartSpy extends EnrichController {
  _EnrichStartSpy(this.onCallStart);

  final void Function() onCallStart;

  @override
  Future<List<String>> start({
    int? limit,
    void Function()? onBatchDone,
  }) async {
    onCallStart();
    return <String>[];
  }
}

/// 准备期取消不开扫；保留其余生产入口。
class _NoScanIngestScanner implements MediaScanner {
  int fullScanCalls = 0;

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    fullScanCalls++;
    return const ScanResult(processed: 0, skipped: 0, removed: 0);
  }

  @override
  Future<(Set<String>, Set<String>, Set<String>)>
      diffAgainstStoreWithIds() async =>
          (<String>{}, <String>{}, <String>{});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void seedLive(AppDatabase db, Iterable<String> ids) {
  for (final id in ids) {
    db.photoMeta.upsert(testPhotoMeta(id));
  }
}

int deletedFlag(AppDatabase db, String id) => db.db
    .select('SELECT deleted FROM photo_meta WHERE id = ?', [id])
    .first['deleted'] as int;

int? deletedAt(AppDatabase db, String id) => db.db
    .select('SELECT deleted_at FROM photo_meta WHERE id = ?', [id])
    .first['deleted_at'] as int?;

String? deletedReason(AppDatabase db, String id) => db.db
    .select('SELECT deleted_reason FROM photo_meta WHERE id = ?', [id])
    .first['deleted_reason'] as String?;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late Directory thumbs;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('w1t1_triple');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    thumbs = Directory('${tmp.path}/thumbs')..createSync();
    PipelineController.resetStartupGate();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_permissionsChannel, (call) async =>
            call.method == 'checkPermissionStatus' ? 1 : null);
  });

  tearDown(() {
    PipelineController.resetStartupGate();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_permissionsChannel, null);
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_photoChannel, null);
    db.close();
    tmp.deleteSync(recursive: true);
  });

  group('B#1 forceAbsent 仍须完整枚举', () {
    test('稳定截断三次：partialEnumeration=true，markAbsent 不落库', () async {
      seedLive(db, List.generate(10, (i) => 'p$i'));
      // 系统自报 10 张，分页每次都只返 p0；连续三次读取同一不变量。
      installPhotoChannel(
          reportedCount: 10,
          pageZero: [assetMap('p0')],
          pages: [
            [assetMap('p0')],
            [assetMap('p0')],
            [assetMap('p0')],
          ]);
      final scanner = _ProductionSourceScanner(db);
      for (var i = 0; i < 3; i++) {
        final result = await scanner.fullScan(forceAbsent: true);
        expect(result.partialEnumeration, isTrue,
            reason: '第 ${i + 1} 次稳定截断仍必须被 assetCountAsync 判为不完整');
        expect(result.removed, 0);
        expect(result.fused, isFalse);
      }
      for (var i = 0; i < 10; i++) {
        expect(deletedFlag(db, 'p$i'), 0,
            reason: 'forceAbsent 不得把残缺 seen 当完整缺席集');
      }
    });

    test('权限被撤/受限范围：枚举一致地空但 DB 有活行 → 仍判不完整',
        () async {
      seedLive(db, ['p0', 'p1']);
      installPhotoChannel(
        reportedCount: 0,
        globalCount: 0,
        emptyAlbums: true,
        pageZero: const <Map<String, Object?>>[],
      );
      final result =
          await _ProductionSourceScanner(db).fullScan(forceAbsent: true);
      expect(result.partialEnumeration, isTrue,
          reason: '同一退化源两次读到空没有自证力，必须拿 DB 活行交叉对账');
      expect(result.removed, 0);
      expect(deletedFlag(db, 'p0'), 0);
      expect(deletedFlag(db, 'p1'), 0);
    });

    test('DB 活行与 seen 零交集：即使计数自洽也判不完整', () async {
      seedLive(db, ['local0', 'local1']);
      installPhotoChannel(
        reportedCount: 2,
        pageZero: [assetMap('store0'), assetMap('store1')],
      );
      final result =
          await _ProductionSourceScanner(db).fullScan(forceAbsent: true);
      expect(result.partialEnumeration, isTrue);
      expect(result.removed, 0, reason: '零交集可能是受限相册范围，禁止落墓碑');
      expect(deletedFlag(db, 'local0'), 0);
      expect(deletedFlag(db, 'local1'), 0);
    });

    test('扫描期间新增照片造成超枚举：数量多属良性，仍可信', () async {
      seedLive(db, ['p0', 'p1']);
      installPhotoChannel(
        reportedCount: 2,
        pageZero: [assetMap('p0'), assetMap('p1'), assetMap('p2')],
      );
      final result = await _ProductionSourceScanner(db).fullScan();
      expect(result.partialEnumeration, isFalse);
      expect(result.fused, isFalse);
      expect(result.removed, 0);
    });

    test('数量漂移复读后重枚举一次：churn 不误报不完整', () async {
      seedLive(db, ['p0', 'p1']);
      final probe = installPhotoChannel(
        reportedCount: 2,
        countSequence: [2, 1, 1, 1],
        pageZero: [assetMap('p0')],
        passSequences: [
          [
            [assetMap('p0')]
          ],
          [
            [assetMap('p0')],
            [assetMap('p2')],
          ],
          [
            [assetMap('p0')],
          ],
        ],
      );
      final result =
          await _ProductionSourceScanner(db).fullScan(forceAbsent: true);
      expect(probe.enumerationPasses, 2,
          reason: '欠枚举后复读总数确有变化，只按新总数重枚举一次');
      expect(probe.countReads, 3,
          reason: '首趟 1 次 + 漂移复读 1 次 + 第二趟 1 次');
      expect(result.partialEnumeration, isFalse);
      expect(result.removed, 1);
      expect(deletedFlag(db, 'p0'), 0);
      expect(deletedFlag(db, 'p1'), 2);
    });

    test('目录列表为空但全局计数非零：仍判不完整且不落墓碑', () async {
      seedLive(db, ['p0', 'p1']);
      installPhotoChannel(
        reportedCount: 2,
        globalCount: 2,
        emptyAlbums: true,
        pageZero: [assetMap('p0')],
      );
      final result = await _ProductionSourceScanner(db)
          .fullScan(forceAbsent: true);
      expect(result.partialEnumeration, isTrue);
      expect(result.removed, 0);
      expect(deletedFlag(db, 'p0'), 0);
      expect(deletedFlag(db, 'p1'), 0);
    });

    test('数量相符但有重复 ID：仍判不完整且不落墓碑', () async {
      seedLive(db, ['p0', 'p1', 'p2']);
      installPhotoChannel(
        reportedCount: 2,
        pageZero: [assetMap('p0')],
        duplicateId: true,
      );
      final result = await _ProductionSourceScanner(db)
          .fullScan(forceAbsent: true);
      expect(result.partialEnumeration, isTrue);
      expect(result.removed, 0);
      expect(deletedFlag(db, 'p2'), 0);
    });

    test('可信枚举 + forceAbsent 仍允许合法批量对账（回归锁）', () async {
      seedLive(db, List.generate(10, (i) => 'p$i'));
      installPhotoChannel(
          reportedCount: 1, pageZero: [assetMap('p0')]);
      final result = await _ProductionSourceScanner(db)
          .fullScan(forceAbsent: true);
      expect(result.partialEnumeration, isFalse);
      expect(result.fused, isFalse);
      expect(result.removed, 9);
      expect(deletedFlag(db, 'p0'), 0);
      expect(deletedFlag(db, 'p9'), 2);
    });

    test('控制器收到 partialEnumeration：落 error 且不制造 fused 出口',
        () async {
      final scanner = _PartialResultScanner(
        result: const ScanResult(
          processed: 1,
          skipped: 0,
          removed: 0,
          partialEnumeration: true,
        ),
      );
      final c = scanContainer(db, thumbs, scanner,
          permission: PermissionState.granted);
      addTearDown(c.dispose);
      await c.read(ingestControllerProvider.notifier).startFullScan();
      final st = c.read(ingestControllerProvider);
      expect(st.phase, IngestPhase.error);
      expect(st.error, '扫描不完整，请检查相册权限后重试');
      expect(st.lastResult, same(scanner.lastResult),
          reason: '残缺枚举结果必须原样落库，禁止制造 fused=true');
      expect(st.lastResult?.fused, isFalse);
      expect(st.lastResult?.partialEnumeration, isTrue);
    });

    testWidgets('真控制器 + 残缺枚举：只给「重试扫描」，无破坏性 CTA 且无 forceAbsent',
        (tester) async {
      final scanner = _PartialResultScanner();
      final c = scanContainer(db, thumbs, scanner,
          permission: PermissionState.granted);
      addTearDown(c.dispose);
      await c.read(ingestControllerProvider.notifier).startFullScan();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('扫描不完整'), findsOneWidget);
      expect(find.text('重试扫描'), findsOneWidget);
      expect(find.text('确认已删除'), findsNothing,
          reason: '残缺枚举下不得亮出二次确认后落墓碑的破坏性出口');
      expect(find.text('这些照片已经删除了吗？'), findsNothing);
      await tester.tap(find.text('重试扫描'));
      await tester.pump();
      expect(scanner.fullScanCalls, 2,
          reason: '重试入口驱动真控制器再跑一轮普通全量扫描');
      expect(scanner.forceAbsentCalls, 0,
          reason: '残缺枚举下唯一出口不得带 forceAbsent 绕过安全门');
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('残缺枚举兼 fused：状态条仍不亮破坏性 CTA（防伪造灯复辟）',
        (tester) async {
      final scanner = _PartialResultScanner(fused: true);
      final c = scanContainer(db, thumbs, scanner,
          permission: PermissionState.granted);
      addTearDown(c.dispose);
      await c.read(ingestControllerProvider.notifier).startFullScan();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
      ));
      await tester.pumpAndSettle();
      expect(c.read(ingestControllerProvider).lastResult?.fused, isTrue,
          reason: '探针必须同时带 fused/partial，否则本负例空转');
      expect(find.text('重试扫描'), findsOneWidget);
      expect(find.text('确认已删除'), findsNothing,
          reason: '即便结果带 fused，残缺枚举也不得亮破坏性出口');
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('取消原因与横幅：非空库提示库可能不完整；首扫不挤掉引导',
        (tester) async {
      Future<void> pumpBar(ScanResult result, bool hasLibrary) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        final fake = _RecordingIngest(IngestState(
          phase: IngestPhase.done,
          hasLibrary: hasLibrary,
          lastResult: result,
        ));
        await tester.pumpWidget(ProviderScope(
          overrides: [ingestControllerProvider.overrideWith(() => fake)],
          child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
        ));
        await tester.pumpAndSettle();
      }

      const interrupted = ScanResult(
        processed: 3,
        skipped: 0,
        removed: 0,
        cancelled: true,
        cancelCause: ScanCancelCause.interrupted,
      );
      await pumpBar(interrupted, true);
      expect(find.text('扫描已取消，库可能不完整'), findsOneWidget);
      expect(find.text('继续扫描'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);

      const beforeStart = ScanResult(
        processed: 0,
        skipped: 0,
        removed: 0,
        cancelled: true,
        cancelCause: ScanCancelCause.cancelledBeforeStart,
      );
      await pumpBar(beforeStart, false);
      expect(find.text('首次使用请先全量扫描'), findsOneWidget,
          reason: '空库首扫取消不得抢走首次使用引导');
      expect(find.text('扫描'), findsOneWidget);
    });
  });

  group('B#4 用户隐藏墓碑永不自动复活', () {
    Future<void> runIncremental(_StoreScanner scanner) async {
      final c = scanContainer(db, thumbs, scanner,
          permission: PermissionState.granted);
      addTearDown(c.dispose);
      // Inject synchronous scheduler to bypass post-frame delay
      c.read(ingestControllerProvider.notifier)
          .setPostFrameSchedulerForTesting((cb) => cb());
      await c.read(ingestControllerProvider.notifier).onAppResumed();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }

    test('hideForever 后 store 仍含该 id：不复活，deleted 保持 2', () async {
      seedLive(db, ['hidden']);
      db.photoMeta.markDeleted(['hidden']);
      db.photoMeta.hideForever(['hidden']);
      final scanner = _StoreScanner({'hidden'}, db);
      await runIncremental(scanner);
      expect(scanner.reviveCalls, 0);
      expect(deletedFlag(db, 'hidden'), 2);
      expect(deletedAt(db, 'hidden'), isNull);
      expect(deletedReason(db, 'hidden'), PhotoMetaDao.deletedReasonUser,
          reason: '用户隐藏必须直接断言来源标记，防止退化为时间戳启发式');
    });

    test('purgeExpired 后 store 仍含该 id：不复活，时间戳已清', () async {
      seedLive(db, ['expired']);
      db.photoMeta.markDeleted(['expired']);
      db.db.execute(
          'UPDATE photo_meta SET deleted_at = ? WHERE id = ?',
          [0, 'expired']);
      expect(db.photoMeta.purgeExpired(), 1);
      final scanner = _StoreScanner({'expired'}, db);
      await runIncremental(scanner);
      expect(scanner.reviveCalls, 0);
      expect(deletedFlag(db, 'expired'), 2);
      expect(deletedAt(db, 'expired'), isNull);
      // B5 CRACK-m1purge：到期清理墓碑改写 'expired'（原 'user'），复活链
      // 语义不变——revive/externallyMissingTombstonedIds 仍只认 external。
      expect(deletedReason(db, 'expired'), PhotoMetaDao.deletedReasonExpired,
          reason: '到期转墓碑也必须清时间戳并写到期来源（非 external，绝不自动复活）');
    });

    test('旧版本遗留 deleted=2 且带时间戳：保守不复活', () async {
      seedLive(db, ['legacy']);
      db.db.execute(
          'UPDATE photo_meta SET deleted = 2, deleted_at = ? WHERE id = ?',
          [DateTime.now().millisecondsSinceEpoch, 'legacy']);
      final scanner = _StoreScanner({'legacy'}, db);
      await runIncremental(scanner);
      expect(scanner.reviveCalls, 0);
      expect(deletedFlag(db, 'legacy'), 2);
      expect(deletedReason(db, 'legacy'), isNot(PhotoMetaDao.deletedReasonExternal),
          reason: '来源不明旧墓碑保守不复活');
    });

    test('外部缺席墓碑文件回归：仍可自动复活（回归锁）', () async {
      seedLive(db, ['external']);
      db.photoMeta.tombstoneMissing(['external']);
      expect(deletedReason(db, 'external'),
          PhotoMetaDao.deletedReasonExternal);
      final scanner = _StoreScanner({'external'}, db);
      await runIncremental(scanner);
      expect(scanner.reviveCalls, 1);
      expect(deletedFlag(db, 'external'), 0);
      expect(deletedReason(db, 'external'), isNull,
          reason: '复活后来源标记必须清掉');
    });

    test('验收 M4：缺失枚举可信度契约不得墓碑或复活，新增仍可幂等收录', () async {
      seedLive(db, ['stable', 'missing', 'returned']);
      db.photoMeta.tombstoneMissing(['returned']);
      final scanner = _MissingTrustScanner({'stable', 'returned', 'new'}, db);
      await runIncremental(scanner);
      expect(scanner.tombstoneCalls, 0,
          reason: 'NoSuchMethodError 不是可信枚举证明');
      expect(scanner.reviveCalls, 0);
      expect(deletedFlag(db, 'missing'), 0);
      expect(deletedFlag(db, 'returned'), 2);
      expect(scanner.synced, ['new']);
    });

    test('增量枚举不可信：跳过墓碑与复活，仍允许幂等新增收录', () async {
      seedLive(db, ['live']);
      db.photoMeta.tombstoneMissing(['live']);
      final scanner = _StoreScanner({'new'}, db, trustVerdict: false);
      await runIncremental(scanner);
      expect(scanner.reviveCalls, 0);
      expect(scanner.tombstoneCalls, 0,
          reason: '残缺 store 集合不得推断为外部删除');
      expect(scanner.synced, ['new'], reason: '新增入库幂等，不受可信度门影响');
      expect(deletedFlag(db, 'live'), 2);
      expect(deletedReason(db, 'live'),
          PhotoMetaDao.deletedReasonExternal);
    });
  });

  group('B#19/N3 H2 准备期取消 → H3 仍挡自动管线', () {
    test('取消→回前台→runIfNeeded 不调用 enrich，冷启动恢复中断态',
        () async {
      final gate = Completer<void>();
      PipelineController.startupGate = gate.future;
      final scanner = _NoScanIngestScanner();
      final c = scanContainer(db, thumbs, scanner,
          permission: PermissionState.granted);
      addTearDown(c.dispose);
      final ingest = c.read(ingestControllerProvider.notifier);

      final run = ingest.startFullScan();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning);
      ingest.requestCancel();
      gate.complete();
      await run;

      expect(scanner.fullScanCalls, 0);
      final afterCancel = c.read(ingestControllerProvider);
      expect(afterCancel.lastResult?.cancelled, isTrue);
      expect(afterCancel.lastResult?.cancelCause,
          ScanCancelCause.cancelledBeforeStart);
      expect(afterCancel.interrupted, isTrue,
          reason: 'H3 门只看 interrupted 与 cancelled；回前台后者会被清');
      expect((await SharedPreferences.getInstance()).getBool(_scanFlag), isTrue,
          reason: '持久标志必须与 in-memory interrupted 同向');

      // 同一 ProviderContainer 追加 enrich 探针替代：用独立容器驱动 H3 门，
      // 状态由 scanContainer 的真实 notifier 写入后注入 fake notifier。
      // 回前台清掉已过期 cancelled，模拟 album_page 的调用顺序。
      await c.read(ingestControllerProvider.notifier).onAppResumed();
      final resumed = c.read(ingestControllerProvider);
      expect(resumed.lastResult, isNull);
      expect(resumed.interrupted, isTrue);

      var enrichCalled = false;
      SharedPreferences.setMockInitialValues({
        _scanFlag: true,
        'active_mode': ActiveMode.cloud.name,
        'active_space': 'test_space',
      });
      final pipelineContainer = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        thumbsDirProvider.overrideWith((ref) async => thumbs),
        enrichControllerProvider.overrideWith(
            () => _EnrichStartSpy(() => enrichCalled = true)),
        ingestControllerProvider.overrideWith(() => _RecordingIngest(resumed)),
      ]);
      addTearDown(pipelineContainer.dispose);
      final thumb = File('${tmp.path}/thumb_p1.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: thumb.path));

      final result = await pipelineContainer
          .read(pipelineControllerProvider.notifier)
          .runIfNeeded();
      expect(result, isFalse);
      expect(enrichCalled, isFalse);

      // 冷启动：持久标志恢复 interrupted，与 H3 门一致。
      final cold = scanContainer(db, thumbs, _NoScanIngestScanner());
      addTearDown(cold.dispose);
      for (var i = 0; i < 50; i++) {
        if (cold.read(ingestControllerProvider).interrupted) break;
        await Future<void>.delayed(Duration.zero);
      }
      expect(cold.read(ingestControllerProvider).interrupted, isTrue);
    });
  });
}

