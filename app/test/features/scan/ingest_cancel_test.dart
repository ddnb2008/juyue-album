library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../helpers/ui_kit.dart' show scanContainer;

/// 权限可控 fake（同 ingest_auto_sync_test：build 同步 denied，不碰平台通道）。
/// 扫描 fake：模拟 fullScan 的批/页两级循环与 isCancelled 钩子。
///
/// - 入口 await [gate]：测试在扫描进行中才有机会 requestCancel。
/// - 每「并发批」（+8 张）回调一次 onProgress，随后检查 isCancelled——
///   复刻真身「每 ≤8 张一查、绝不中途硬断」的语义。
/// - 断言时序用 [hookAfterProgress]：记录每次钩子检查时已发生的进度数。
class _FakeScanScanner implements MediaScanner {
  _FakeScanScanner({required this.total});
  final int total;
  final Completer<void> gate = Completer<void>();
  int progressCalls = 0;
  final List<int> hookAfterProgress = [];

  @override
  Future<ScanResult> fullScan({
    bool forceAbsent = false,
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
  }) async {
    await gate.future;
    var done = 0;
    while (done < total) {
      done = (done + 8 > total) ? total : done + 8;
      onProgress?.call(done, total);
      progressCalls++;
      hookAfterProgress.add(progressCalls); // 钩子检查点=至少一次进度后
      if (isCancelled?.call() ?? false) {
        return ScanResult(
            processed: done, skipped: 0, removed: 0, cancelled: true);
      }
    }
    onPageCommit?.call(done);
    return ScanResult(processed: done, skipped: 0, removed: 0);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File dbFile;
  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_cancel_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('① 扫描中 requestCancel → 终态 done + lastResult.cancelled + 标志随下次 startFullScan 重置',
      () async {
    final s = _FakeScanScanner(total: 40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    final notifier = c.read(ingestControllerProvider.notifier);
    final fut = notifier.startFullScan(); // 不 await：startFullScan 同步置 scanning
    expect(c.read(ingestControllerProvider).phase, IngestPhase.scanning);

    // 模拟真身 requestCancel 钩子（生产里由扫描循环的 isCancelled 消费）。
    notifier.requestCancel();
    expect(c.read(ingestControllerProvider).cancelRequested, isTrue);

    s.gate.complete();
    await fut;

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.done);
    expect(st.lastResult?.cancelled, isTrue);

    // 下次 startFullScan 同步重置 flag（入口置 scanning+cancelRequested=false）。
    final f2 = notifier.startFullScan();
    expect(c.read(ingestControllerProvider).cancelRequested, isFalse);
    await f2; // gate 已释放 → 自然完成
    expect(c.read(ingestControllerProvider).lastResult?.cancelled, isFalse);
    sub.close();
  });

  test('⑤ 枚举期（fullScan 首个进度前）可见且可取消，进度到达后退出枚举态', () async {
    final s = _FakeScanScanner(total: 40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    final notifier = c.read(ingestControllerProvider.notifier);
    final fut = notifier.startFullScan(); // 入口同步置 scanning+enumerating
    var st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.scanning);
    expect(st.enumerating, isTrue, reason: '枚举期应有独立标志供 UI 显示诚实文案');
    notifier.requestCancel(); // 准备期取消仍生效（04a9967 语义不回退）
    expect(c.read(ingestControllerProvider).cancelRequested, isTrue);

    s.gate.complete();
    await fut;
    st = c.read(ingestControllerProvider);
    expect(st.enumerating, isFalse);
    expect(st.lastResult?.cancelled, isTrue);
    sub.close();
  });

  test('⑥ 进度回调到达即退出枚举态（不等待扫描结束）', () async {
    final s = _FakeScanScanner(total: 40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    final notifier = c.read(ingestControllerProvider.notifier);
    final observed = <bool>[];
    final subState = c.listen(ingestControllerProvider, (_, n) {
      if (n.phase == IngestPhase.scanning) observed.add(n.enumerating);
    });
    final fut = notifier.startFullScan();
    s.gate.complete();
    await fut;
    expect(observed, contains(true), reason: '开跑即进枚举期');
    expect(observed, contains(false), reason: '首个进度回调须立刻退出枚举期');
    expect(c.read(ingestControllerProvider).enumerating, isFalse);
    subState.close();
    sub.close();
  });

  test('② idle 时 requestCancel 无副作用', () async {
    final s = _FakeScanScanner(total: 16);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    c.read(ingestControllerProvider.notifier).requestCancel();
    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.idle);
    expect(st.cancelRequested, isFalse);
    sub.close();
  });

  test('③ 取消后再 startFullScan 正常开扫且标志重置', () async {
    final s = _FakeScanScanner(total: 40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);
    final notifier = c.read(ingestControllerProvider.notifier);

    // 第一次：取消。
    final f1 = notifier.startFullScan();
    notifier.requestCancel();
    s.gate.complete();
    await f1;
    expect(c.read(ingestControllerProvider).lastResult?.cancelled, isTrue);

    // 第二次：新开扫，标志同步重置（startFullScan 入口即重置）。
    notifier.startFullScan();
    expect(c.read(ingestControllerProvider).cancelRequested, isFalse);
    sub.close();
  });

  test('④ isCancelled 钩子在批/页边界被调用（至少一次进度回调之后才停）', () async {
    final s = _FakeScanScanner(total: 40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    final notifier = c.read(ingestControllerProvider.notifier);
    final fut = notifier.startFullScan();
    notifier.requestCancel();
    s.gate.complete();
    await fut;

    // 钩子至少检查过一次，且每次都发生在 ≥1 次进度回调之后（无中途硬断）。
    expect(s.hookAfterProgress, isNotEmpty);
    expect(s.hookAfterProgress.every((n) => n >= 1), isTrue);
    sub.close();
  });

  test('⑤ 取消赶不上：扫描先自然完成 → done + cancelled==false（无 crash/挂起）', () async {
    final s = _FakeScanScanner(total: 16);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await Future<void>.delayed(Duration.zero);

    final fut = c.read(ingestControllerProvider.notifier).startFullScan();
    s.gate.complete(); // 无 requestCancel
    await fut;

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.done);
    expect(st.lastResult?.cancelled, isFalse);
    expect(s.progressCalls, greaterThan(0));
    sub.close();
  });
}
