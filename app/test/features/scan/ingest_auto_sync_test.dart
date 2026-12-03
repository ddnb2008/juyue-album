library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
// 偏好平台故障注入沿用现有传递依赖。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController, scanContainer;

/// noSuchMethod 兜底 fake：只实现 diff/sync 两个被测方法。
/// syncAssetsByIds 签名照抄真身（media_scanner.dart:97）：
/// Future&lt;int&gt; syncAssetsByIds(Iterable&lt;String&gt;)——noSuchMethod 不豁免
/// 已声明的非法 override。
class _FakeScanner implements MediaScanner {
  _FakeScanner(this.added);
  final Set<String> added;
  int syncCalls = 0;
  // 验收 M4：合成完整枚举夹具显式声明可信，不依赖生产的缺方法兜底。
  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;
  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async => (added, <String>{}, added);
  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async => ++syncCalls;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}


/// 空库改道探针：记录全量扫描/增量入库调用（T1a）。
class _RouteProbeScanner implements MediaScanner {
  int fullScanCalls = 0;
  int syncCalls = 0;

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
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async =>
      (<String>{}, <String>{}, <String>{});

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    syncCalls++;
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 批 bump 探针：入库 [count] 张、每张回调一次 onCommit（镜像真身逐张频率）。
class _BatchCommitScanner implements MediaScanner {
  _BatchCommitScanner(this.count);
  final int count;
  int syncCalls = 0;
  int commitCalls = 0;

  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    final added = {for (var i = 0; i < count; i++) 'new$i'};
    return (added, <String>{}, added);
  }

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    syncCalls++;
    for (var i = 0; i < count; i++) {
      commitCalls++;
      onCommit?.call(commitCalls);
    }
    return count;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 中途异常探针：回调 [throwAfter] 次后抛出，验证异常安全（T1c）。
class _ThrowMidSyncScanner implements MediaScanner {
  _ThrowMidSyncScanner(this.throwAfter);
  final int throwAfter;
  int commitCalls = 0;

  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    final added = {for (var i = 0; i < throwAfter; i++) 'new$i'};
    return (added, <String>{}, added);
  }

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    for (var i = 0; i < throwAfter; i++) {
      commitCalls++;
      onCommit?.call(commitCalls);
    }
    throw StateError('增量中途异常（测试注入）');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// E1：偏好平台读取失败注入（getAll 抛）——命中 _initInterruptedFlag 的 catch。
class _ReadFailureStore extends InMemorySharedPreferencesStore {
  _ReadFailureStore() : super.withData({});

  @override
  Future<Map<String, Object>> getAll() async => throw StateError('偏好读取失败');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File dbFile;
  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  /// permission_handler 平台通道 mock：onAppResumed 不再信任 provider 缓存、
  /// 直接实时查平台，FakePermissionController 驱动不了该路径，只能在此
  /// mock 通道返回值（PermissionStatus 枚举序：0=denied 1=granted）。
  void bindPermissionMock(int Function() statusValue) {
    const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async =>
            call.method == 'checkPermissionStatus' ? statusValue() : null);
    addTearDown(() => TestWidgetsFlutterBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));
  }

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_sync_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('权限 denied→granted 升档自动触发增量（⑪竞态修复）', () async {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _FakeScanner({'new1', 'new2'});
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    expect(c.read(ingestControllerProvider).lastIncrementalCount, isNull); // 未同步

    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero); // scanner await db 后续帧

    expect(s.syncCalls, 1);
    // 审计 245（2026-11-13）：pill 取 scanner 实际入库数（fake 回 1），
    // 不再虚报请求集大小 2。
    expect(c.read(ingestControllerProvider).lastIncrementalCount, 1);
    sub.close();
  });

  testWidgets('onAppResumed：已授权时直接补增量（后台新拍照片）', (tester) async {
    bindPermissionMock(() => 1); // 平台实时 granted
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _FakeScanner({'x'});
    final c = scanContainer(db, thumbs, s);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await tester.pump();
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await tester.pump();
    await tester.pump();
    expect(s.syncCalls, 1);

    // 注入同步调度器，让 postFrameCallback 立即执行
    c.read(ingestControllerProvider.notifier).setPostFrameSchedulerForTesting((cb) => cb());

    await c.read(ingestControllerProvider.notifier).onAppResumed();
    await tester.pumpAndSettle(); // 等待同步完成
    expect(s.syncCalls, 2); // resume 再跑一次 diff
    sub.close();
    c.dispose(); // 清理定时器
  });

  test('onAppResumed：实时权限未授权则早退——provider 缓存 granted 也放不了行', () async {
    bindPermissionMock(() => 0); // 平台实时 denied（用户刚在系统设置收回）
    final s = _FakeScanner({'z'});
    // provider 缓存 granted：旧代码据此放行（会跑增量），新代码必须实时查询拦住。
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    expect(s.syncCalls, 0);

    await c.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(s.syncCalls, 0); // 未跑增量
    expect(c.read(ingestControllerProvider).lastIncrementalCount, isNull);
    expect(db.photoMeta.count(), 0); // 未碰 DB（不落库不落墓碑）
    sub.close();
  });

  test('权限一直 denied：不触发任何扫描', () async {
    final s = _FakeScanner({'y'});
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(s.syncCalls, 0);
    expect(c.read(ingestControllerProvider).lastIncrementalCount, isNull);
    sub.close();
  });

  // ── Task 1: scanner tombstoneMissing delegation ─────────────────
  test('MediaScanner.tombstoneMissing 委托 DAO', () async {
    // 插入测试数据
    db.photoMeta.upsert(PhotoMeta(
        id: 's1', path: '/s1.jpg', sha256: 'sha1',
        modality: MediaModality.photo));
    db.photoMeta.upsert(PhotoMeta(
        id: 's2', path: '/s2.jpg', sha256: 'sha2',
        modality: MediaModality.photo));
    final scanner = MediaScanner(db: db, preprocessor: Preprocessor(dao: db.photoMeta, thumbsDir: thumbs));
    final n = scanner.tombstoneMissing(['s1']);
    expect(n, 1);
    expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['s1']).first['deleted'], 2);
    expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['s2']).first['deleted'], 0);
  });

  // ── Task 1: ingest controller 消费 missing ──────────────────────
  test('增量同步消费 missing 集落墓碑（≤15% 正常路径）', () async {
    // 准备：100 张活照片 + 10 张 missing（10% ≤ 15%）
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'live$i', path: '/live$i.jpg', sha256: 'sha$i',
          modality: MediaModality.photo));
    }
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'miss$i', path: '/miss$i.jpg', sha256: 'sham$i',
          modality: MediaModality.photo));
    }
    final missing = <String>{for (var i = 0; i < 10; i++) 'miss$i'};
    final s = _FakeScannerWithMissing(<String>{}, missing, db);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // 断言：10 张 missing 落墓碑
    expect(s.tombstoneCalls, 1);
    expect(s.tombstonedIds, missing);
    for (var i = 0; i < 10; i++) {
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['miss$i']).first['deleted'], 2);
    }
    sub.close();
  });

  test('增量同步 >15% 熔断不调 tombstoneMissing', () async {
    // 准备：100 张活照片 + 20 张 missing（20% > 15%）
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'live$i', path: '/live$i.jpg', sha256: 'sha$i',
          modality: MediaModality.photo));
    }
    for (var i = 0; i < 20; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'miss$i', path: '/miss$i.jpg', sha256: 'sham$i',
          modality: MediaModality.photo));
    }
    final missing = <String>{for (var i = 0; i < 20; i++) 'miss$i'};
    final s = _FakeScannerWithMissing(<String>{}, missing, db);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // 断言：熔断，不调 tombstoneMissing
    expect(s.tombstoneCalls, 0);
    // 数据未动
    for (var i = 0; i < 20; i++) {
      expect(db.db.select('SELECT deleted FROM photo_meta WHERE id = ?', ['miss$i']).first['deleted'], 0);
    }
    sub.close();
  });

  test('增量同步 missing 消费调用 scanner.tombstoneMissing', () async {
    // 准备：100 张活照片 + 5 张 missing（5% ≤ 15%）
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'live$i', path: '/live$i.jpg', sha256: 'sha$i',
          modality: MediaModality.photo));
    }
    for (var i = 0; i < 5; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'miss$i', path: '/miss$i.jpg', sha256: 'sham$i',
          modality: MediaModality.photo));
    }
    final missing = <String>{for (var i = 0; i < 5; i++) 'miss$i'};
    final s = _FakeScannerWithMissing(<String>{}, missing, db);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(s.tombstoneCalls, 1);
    expect(s.tombstonedIds, missing);
    sub.close();
  });

  test('增量同步纯减量轮次推库版本（#34：墓碑路径漏 bump）', () async {
    // 准备：100 张活照片 + 3 张 missing（3% ≤ 15%，正常落墓碑），added
    // 为空=纯减量轮次。libraryProvider/mergedLibraryProvider 只靠手动
    // bump 重建（无 DB 流监听）：修复前墓碑路径不推版本，相册网格继续
    // 渲染已在系统相册删除的照片，直到无关事件触发 bump。
    for (var i = 0; i < 100; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'live$i', path: '/live$i.jpg', sha256: 'sha$i',
          modality: MediaModality.photo));
    }
    for (var i = 0; i < 3; i++) {
      db.photoMeta.upsert(PhotoMeta(
          id: 'miss$i', path: '/miss$i.jpg', sha256: 'sham$i',
          modality: MediaModality.photo));
    }
    final missing = <String>{for (var i = 0; i < 3; i++) 'miss$i'};
    final s = _FakeScannerWithMissing(<String>{}, missing, db);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    expect(c.read(libraryVersionProvider), 0);
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // 断言：墓碑落库且库版本恰推一次。
    expect(s.tombstoneCalls, 1);
    expect(c.read(libraryVersionProvider), 1);
    sub.close();
  });

  // ── 审计 236/328（2026-11-13）：增量成功刷新 hasLibrary 三态 + 清中断态 ──
  test('增量收录成功：hasLibrary 置真、interrupted 与持久标志同步清零', () async {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    // 启动前残留「上次扫描被杀」标志 → interrupted=true（T7 启动恢复路径）。
    SharedPreferences.setMockInitialValues({'scan_in_progress': true});
    final s = _FakeScanner({'n1'});
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    addTearDown(sub.close);
    // 等启动检测把 interrupted 落位。
    var landed = false;
    for (var i = 0; i < 50 && !landed; i++) {
      landed = c.read(ingestControllerProvider).interrupted;
      await Future<void>.delayed(Duration.zero);
    }
    expect(landed, isTrue, reason: '前置：残留标志须先恢复为中断态');
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('scan_in_progress'), isTrue);

    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    final st = c.read(ingestControllerProvider);
    expect(s.syncCalls, 1);
    expect(st.lastIncrementalCount, 1);
    expect(st.hasLibrary, isTrue,
        reason: '236：增量收录后首扫 banner 三态必须刷新，'
            '不能冻结在启动时的空库判定');
    expect(st.interrupted, isFalse,
        reason: '328：diff 是全库对账，被中断扫描缺的照片以 added 补齐后，'
            '「继续扫描」CTA 不得永久残留');
    expect((await SharedPreferences.getInstance()).getBool('scan_in_progress'),
        isFalse,
        reason: '328：内存中断态与持久标志两条通道恒一致');
  });

  // ── 审计 245（2026-11-13）：请求 3 张、实际入库 1 张 → pill 只报 1 ──
  test('收录计数取 scanner 实回值（逐资产失败不虚报请求量）', () async {
    // T1a 改道后增量路径的入库前置：库非空才走增量（空库已改道全量扫描）。
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _FakeScanner({'a', 'b', 'c'}); // syncAssetsByIds 返回 1
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(Duration.zero);
    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(s.syncCalls, 1);
    expect(c.read(ingestControllerProvider).lastIncrementalCount, 1,
        reason: '245：逐资产失败被 scanner 吞掉时，pill 不再虚报请求集大小');
    sub.close();
  });
  // ── scanbar-ux T1（2026-11-15）：空库改道全扫 + syncing 旗标 + 批 bump ──
  test('空库自动同步改道 startFullScan（T1a：首摄=真扫描）', () async {
    final s = _RouteProbeScanner();
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    var sawScanning = false;
    final sub = c.listen(ingestControllerProvider, (_, n) {
      if (n.phase == IngestPhase.scanning) sawScanning = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(db.photoMeta.count(), 0, reason: '前置：库确为空（改道判据真源）');

    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    var done = false;
    for (var i = 0; i < 50 && !done; i++) {
      done = c.read(ingestControllerProvider).phase == IngestPhase.done;
      await Future<void>.delayed(Duration.zero);
    }
    sub.close();
    expect(sawScanning, isTrue,
        reason: 'T1a：空库首摄必须真进 scanning 态（钉顶进度条+每页 bump）');
    expect(done, isTrue, reason: 'T1a：fake 全扫返回即落 done 终态（管线经 done 监听接续）');
    expect(s.fullScanCalls, 1);
    expect(s.syncCalls, 0, reason: 'T1a：空库改道后不再走增量入库');
  });

  test('存量库增量同步按批 bump 库版本（T1b：onCommit 50 张/批）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    const n = 50;
    final s = _BatchCommitScanner(n);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    await Future<void>.delayed(Duration.zero);
    expect(c.read(libraryVersionProvider), 0);

    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    sub.close();
    expect(s.syncCalls, 1);
    expect(s.commitCalls, n,
        reason: 'T1b：scanner 每张成功落库回调一次（对齐全扫 onPageCommit 频率）');
    expect(c.read(libraryVersionProvider), 2,
        reason: 'T1b：1 次批 bump（onCommit@50）+1 次轮末条件 bump（#34 语义保留）');
  });

  test('增量同步中途异常：已发生批 bump 保留且 syncing 复位（T1 异常安全）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _ThrowMidSyncScanner(55); // @50 已落一次批 bump，第 55 张后抛
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    await Future<void>.delayed(Duration.zero);
    expect(c.read(libraryVersionProvider), 0);

    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    var bumped = 0;
    for (var i = 0; i < 50 && bumped == 0; i++) {
      bumped = c.read(libraryVersionProvider);
      await Future<void>.delayed(Duration.zero);
    }
    // 再放几帧让异常路径收尾（catch 落账 + finally 复位）。
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    sub.close();
    expect(bumped, 1, reason: '异常前 @50 的批 bump 已发生');
    expect(c.read(libraryVersionProvider), 1,
        reason: 'T1 异常安全：批 bump 无回滚、轮末 bump 不可达（catch 只落账）');
    expect(c.read(ingestControllerProvider).syncing, isFalse,
        reason: 'T1d：finally 必须复位 syncing，异常路径也不例外');
    expect(c.read(ingestControllerProvider).phase, IngestPhase.idle,
        reason: '增量失败只落日志不改相位（既有语义不变）');
    expect(c.read(ingestControllerProvider).lastIncrementalCount, isNull,
        reason: '异常路径不落收录 pill');
    expect(s.commitCalls, 55);
  });

  test('syncing 旗标生命周期：增量轮内 true→轮末复位 false（T1d）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _BatchCommitScanner(3);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    var sawSyncing = false;
    final sub = c.listen(ingestControllerProvider, (_, n) {
      if (n.syncing) sawSyncing = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(c.read(ingestControllerProvider).syncing, isFalse);

    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    sub.close();
    expect(s.syncCalls, 1);
    expect(sawSyncing, isTrue, reason: 'T1d：增量轮内 syncing 必须真实置位');
    expect(c.read(ingestControllerProvider).syncing, isFalse,
        reason: 'T1d：轮末 finally 复位');
  });

  // ── E1（2026-11-26）：SP 读取失败路径——_initInterruptedFlag 的 catch
  // （ingest_controller.dart:417-419）即被测行为：对账照常完成、不误报中断。──
  test('偏好读取抛异常：启动对账照常完成且不误报中断', () async {
    SharedPreferences.resetStatic();
    final platform = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _ReadFailureStore();
    addTearDown(() {
      SharedPreferencesStorePlatform.instance = platform;
      SharedPreferences.resetStatic();
    });
    final s = _FakeScanner(<String>{});
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    var st = c.read(ingestControllerProvider);
    expect(st.reconciled, isFalse, reason: '前置：首帧尚未对账');
    for (var i = 0; i < 50 && !st.reconciled; i++) {
      await Future<void>.delayed(Duration.zero);
      st = c.read(ingestControllerProvider);
    }
    expect(st.reconciled, isTrue, reason: 'SP 读失败不得卡死启动对账');
    expect(st.interrupted, isFalse, reason: 'SP 不可用=当无中断处理');
    expect(st.phase, IngestPhase.idle);
  });
}

/// noSuchMethod 兜底 fake：实现 diff/tombstoneMissing 两个被测方法。
class _FakeScannerWithMissing implements MediaScanner {
  _FakeScannerWithMissing(this.added, this.missing, this.db);
  final Set<String> added;
  final Set<String> missing;
  @override
  final AppDatabase db;
  int tombstoneCalls = 0;
  Set<String>? tombstonedIds;
  // 验收 M4：该夹具专测 missing 阈值，完整枚举可信度须显式提供。
  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;
  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async => (added, missing, added);
  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async => 0;
  @override
  int tombstoneMissing(Iterable<String> ids) {
    tombstoneCalls++;
    tombstonedIds = ids.toSet();
    // Delegate to real DAO to actually update the database
    return db.photoMeta.tombstoneMissing(ids);
  }
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
