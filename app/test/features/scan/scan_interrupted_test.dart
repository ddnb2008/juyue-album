library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../helpers/ui_kit.dart' show scanContainer;

/// T7：全量扫描中断断点（A2 缺陷）——进程被杀于扫描中 → SP 残留
/// scan_in_progress=true → 下次启动恢复「上次扫描被中断/继续扫描」CTA。
/// 标志生命周期：扫描真正开跑前置 true，终态（成功/取消/错误）finally 清除。

const _kFlag = 'scan_in_progress';

/// 等待 SP 标志到位（getInstance/setBool 均异步，轮询微任务至多 50 轮）。
Future<bool> _flagIs(SharedPreferences sp, bool v) async {
  for (var i = 0; i < 50; i++) {
    if (sp.getBool(_kFlag) == v) return true;
    await Future<void>.delayed(Duration.zero);
  }
  return sp.getBool(_kFlag) == v;
}

/// 等待控制器 interrupted 标志异步落位（启动检测同轮数上限）。
Future<bool> _interruptedLanded(ProviderContainer c) async {
  for (var i = 0; i < 50; i++) {
    if (c.read(ingestControllerProvider).interrupted) return true;
    await Future<void>.delayed(Duration.zero);
  }
  return c.read(ingestControllerProvider).interrupted;
}

/// 门控扫描 fake（同 ingest_cancel_test 惯用形态）。
class _GateScanner implements MediaScanner {
  _GateScanner(this.total) : gate = Completer<void>();
  final int total;
  final Completer<void> gate;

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
      if (isCancelled?.call() ?? false) {
        return ScanResult(
            processed: done, skipped: 0, removed: 0, cancelled: true);
      }
    }
    return ScanResult(processed: done, skipped: 0, removed: 0);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 错误扫描 fake：fullScan 直接抛。
class _ThrowingScanner implements MediaScanner {
  @override
  Future<ScanResult> fullScan({
    bool forceAbsent = false,
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
  }) async => throw StateError('boom');

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// widget 测试用：计数 startFullScan 并同步置 scanning（复刻真身入口的
/// 全新 state 构造语义——interrupted 随之自然清零）。
class _CountingIngest extends IngestController {
  _CountingIngest(this.initial);
  final IngestState initial;
  int scanCalls = 0;

  @override
  IngestState build() => initial;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {
    scanCalls++;
    state = IngestState(phase: IngestPhase.scanning, startedAt: DateTime.now());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File dbFile;
  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmpDir = Directory.systemTemp.createTempSync('scan_interrupted_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('① 扫描开始即写 scan_in_progress=true（gate 未放行=仍在扫描中）',
      () async {
    final s = _GateScanner(40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final sp = await SharedPreferences.getInstance();

    final fut = c.read(ingestControllerProvider.notifier).startFullScan();
    expect(await _flagIs(sp, true), isTrue,
        reason: '扫描进行中标志必须已落 true');

    s.gate.complete();
    await fut;
  });

  test('② 成功终态清除标志', () async {
    final s = _GateScanner(16);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final sp = await SharedPreferences.getInstance();

    final fut = c.read(ingestControllerProvider.notifier).startFullScan();
    expect(await _flagIs(sp, true), isTrue);
    s.gate.complete();
    await fut;

    expect(c.read(ingestControllerProvider).phase, IngestPhase.done);
    expect(sp.getBool(_kFlag), isFalse);
  });

  test('③ 取消终态也清除标志（取消走正常终态分支，最易漏清的路径）', () async {
    final s = _GateScanner(40);
    final c = scanContainer(db, thumbs, s);
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final sp = await SharedPreferences.getInstance();
    final notifier = c.read(ingestControllerProvider.notifier);

    final fut = notifier.startFullScan();
    expect(await _flagIs(sp, true), isTrue);
    notifier.requestCancel();
    s.gate.complete();
    await fut;

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.done);
    expect(st.lastResult?.cancelled, isTrue);
    expect(sp.getBool(_kFlag), isFalse);
  });

  test('④ 错误终态清除标志（finally 兜底，无残留 true）', () async {
    final c = scanContainer(db, thumbs, _ThrowingScanner());
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);
    final sp = await SharedPreferences.getInstance();

    await c.read(ingestControllerProvider.notifier).startFullScan();

    expect(c.read(ingestControllerProvider).phase, IngestPhase.error);
    expect(sp.getBool(_kFlag), isFalse);
  });

  test('⑤ 启动时残留 true → interrupted=true 且 phase 非 scanning；'
      '检测本身不清标志（再次被杀仍可感知）', () async {
    SharedPreferences.setMockInitialValues({_kFlag: true});
    final c = scanContainer(db, thumbs, _GateScanner(8));
    addTearDown(c.dispose);

    expect(await _interruptedLanded(c), isTrue,
        reason: '启动检测必须把残留标志恢复为 interrupted 态');
    final st = c.read(ingestControllerProvider);
    expect(st.interrupted, isTrue);
    expect(st.phase, isNot(IngestPhase.scanning));
    expect(await SharedPreferences.getInstance()
        .then((sp) => sp.getBool(_kFlag)), isTrue);
  });

  testWidgets('⑥ 中断态渲染「上次扫描被中断/继续扫描」，点按恰一次开扫并清标志',
      (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _CountingIngest(
          const IngestState(
              phase: IngestPhase.idle,
              hasLibrary: true,
              interrupted: true))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('上次扫描被中断'), findsOneWidget);
    expect(find.text('继续扫描'), findsOneWidget);

    await tester.tap(find.text('继续扫描'));
    await tester.pump();

    final fake =
        container.read(ingestControllerProvider.notifier) as _CountingIngest;
    expect(fake.scanCalls, 1);
    final st = container.read(ingestControllerProvider);
    expect(st.interrupted, isFalse); // 全新 state 构造自然清零
    expect(st.phase, IngestPhase.scanning);
  });

  testWidgets('⑦ 未中断 → 无中断横幅与「继续扫描」（防常驻假横幅）', (tester) async {
    final container = ProviderContainer(overrides: [
      ingestControllerProvider.overrideWith(() => _CountingIngest(
          const IngestState(phase: IngestPhase.idle, hasLibrary: true))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('上次扫描被中断'), findsNothing);
    expect(find.text('继续扫描'), findsNothing);
  });

  // ── 审计 92（2026-11-13）：公开错误字段不再携带原始异常文本 ──────────
  test('错误终态 error 为短中文提示，原始异常只落 debugPrint', () async {
    final c = scanContainer(db, thumbs, _ThrowingScanner());
    addTearDown(c.dispose);
    await Future<void>.delayed(Duration.zero);

    await c.read(ingestControllerProvider.notifier).startFullScan();

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.error);
    expect(st.error, '内部错误，请重试',
        reason: '92：raw e.toString()（英文/路径/栈）不再进用户可见错误字段');
    expect(st.error, isNot(contains('boom')));
  });
}
