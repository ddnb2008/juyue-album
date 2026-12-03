/// D-1（用户反馈 #2）：启动对账前不撒谎 + 增量可见 + 续扫 CTA 泛化。
/// 真路径断言：真实 IngestController + 真实 DB done 集判据；widget 层
/// 只替 notifier 的 startFullScan 记录调用，不替判据本身。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/data/media/media_scanner.dart'
    show ScanCancelCause, ScanResult;
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';

import '../../helpers/db_kit.dart' show tempDb, testPhotoMeta;
import '../../helpers/ui_kit.dart' show FakePermissionController;

class _MutableIngest extends IngestController {
  _MutableIngest(this.initial);
  final IngestState initial;
  final List<bool> scanCalls = [];

  @override
  IngestState build() => initial;

  void publish(IngestState next) => state = next;

  @override
  Future<void> startFullScan({bool forceAbsent = false}) async {
    scanCalls.add(forceAbsent);
  }

  /// 测试替身不跑真实增量（避免 spinner 永久动画阻断 pumpAndSettle）。
  @override
  void ensureAutoSync() {}
}

Widget _bar(IngestController fake, {Widget? body}) => ProviderScope(
      overrides: [ingestControllerProvider.overrideWith(() => fake)],
      child: MaterialApp(
        home: Scaffold(body: body ?? const IngestStatusBar()),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('① reconcile-before-render', () {
    testWidgets('未对账：中性文案，不闪「首次使用/库为空/已入库 0 张」；落位后显真实态',
        (tester) async {
      final fake = _MutableIngest(const IngestState(reconciled: false));
      await tester.pumpWidget(_bar(fake));
      await tester.pumpAndSettle();

      expect(find.text('正在确认相册状态…'), findsOneWidget);
      expect(find.textContaining('首次使用'), findsNothing);
      expect(find.textContaining('库为空'), findsNothing);
      expect(find.textContaining('已入库 0 张'), findsNothing);

      fake.publish(const IngestState(
          reconciled: true, phase: IngestPhase.idle, hasLibrary: false));
      await tester.pumpAndSettle();
      expect(find.text('首次使用请先全量扫描'), findsOneWidget);
      expect(find.text('正在确认相册状态…'), findsNothing);
    });

    testWidgets('相册页空库 + 未对账：中性占位，落位后才显「库为空」', (tester) async {
      final fake = _MutableIngest(const IngestState(reconciled: false));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ingestControllerProvider.overrideWith(() => fake),
          permissionControllerProvider.overrideWith(() => FakePermissionController()),
          mergedLibraryProvider.overrideWith((ref) async => <PhotoMeta>[]),
          dayRowsProvider.overrideWith((ref) async => []),
        ],
        child: const MaterialApp(home: AlbumPage()),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('正在确认相册状态'), findsWidgets);
      expect(find.text('库为空'), findsNothing);

      fake.publish(const IngestState(
          reconciled: true, phase: IngestPhase.idle, hasLibrary: false));
      await tester.pumpAndSettle();
      expect(find.text('库为空'), findsOneWidget);
    });
  });

  group('② incremental visibility', () {
    testWidgets('syncing=true & phase=idle → 扫描中（增量）；false → 回归既有空态收起',
        (tester) async {
      final fake = _MutableIngest(const IngestState(
          reconciled: true, phase: IngestPhase.idle, syncing: true));
      await tester.pumpWidget(_bar(fake));
      await tester.pump();
      expect(find.text('扫描中（增量）'), findsOneWidget);
      expect(find.text('已入库 0 张'), findsNothing);
      // 不确定度 affordance：同步 icon（无总量分母，不谎报进度）。
      expect(find.byIcon(Icons.sync_outlined), findsOneWidget);

      fake.publish(const IngestState(
          reconciled: true, phase: IngestPhase.idle, syncing: false));
      await tester.pump();
      expect(find.text('扫描中（增量）'), findsNothing);
      // 非空库且无进行中工作 → 既有行为：整条收起。
      expect(find.textContaining('已入库'), findsNothing);
    });
  });

  // 2026-11-21 用户反馈：backlog 不再驱动常驻「继续扫描」——与启动自动
  // 管线（runIfNeeded）和顶栏重扫入口重复。真 DB todo 仍是后台消化对象，
  // 但不改变空闲态 UI；「继续扫描」只留真中断/取消/首扫取消恢复三态。
  group('③ 续扫 CTA 仅真中断/取消态（backlog 去常驻）', () {
    testWidgets('idle + 库内 todo 非空：状态条整条收起，无常驻「继续扫描」',
        (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('pending', thumbPath: '/tmp/pending.jpg'));
      final fake = _MutableIngest(const IngestState(
          reconciled: true, phase: IngestPhase.idle, hasLibrary: true));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ingestControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
          pipelineControllerProvider.overrideWith(() => _NoopPipeline()),
        ],
        child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
      ));
      await tester.pumpAndSettle();
      expect(find.text('继续扫描'), findsNothing);
      expect(find.byType(FilledButton), findsNothing,
          reason: '欠账由 runIfNeeded 自动消化，空闲相册页不留常驻重扫/续扫按钮');
      expect(find.textContaining('已入库'), findsNothing);
      expect(fake.scanCalls, isEmpty);
    });

    testWidgets('idle + 库内 todo 非空 + 本轮重扫未变化>0：披露行可见且按钮=重扫',
        (tester) async {
      final db = tempDb();
      db.photoMeta.upsert(testPhotoMeta('pending', thumbPath: '/tmp/pending.jpg'));
      final fake = _MutableIngest(IngestState(
          reconciled: true,
          phase: IngestPhase.idle,
          hasLibrary: true,
          lastResult: const ScanResult(
              processed: 0, skipped: 0, removed: 0, unchanged: 2590)));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ingestControllerProvider.overrideWith(() => fake),
          appDatabaseProvider.overrideWith((ref) async => db),
          pipelineControllerProvider.overrideWith(() => _NoopPipeline()),
        ],
        child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
      ));
      await tester.pumpAndSettle();
      expect(find.text('未变化 2590 张跳过，更新 0 张'), findsOneWidget);
      expect(find.text('重扫'), findsOneWidget);
      expect(find.text('继续扫描'), findsNothing,
          reason: '本会话重扫已完成，不得读成未完成的续扫');
    });

    testWidgets('interrupted idle：按钮仍为「继续扫描」（真中断回归锁）',
        (tester) async {
      final fake = _MutableIngest(const IngestState(
          reconciled: true,
          phase: IngestPhase.idle,
          hasLibrary: true,
          interrupted: true));
      await tester.pumpWidget(_bar(fake));
      await tester.pumpAndSettle();
      expect(find.text('上次扫描被中断'), findsOneWidget);
      expect(find.text('继续扫描'), findsOneWidget);
      await tester.tap(find.text('继续扫描'));
      await tester.pump();
      expect(fake.scanCalls, [false]);
    });

    testWidgets('中途取消：按钮仍为「继续扫描」（取消回归锁）', (tester) async {
      final fake = _MutableIngest(IngestState(
          reconciled: true,
          phase: IngestPhase.done,
          hasLibrary: true,
          lastResult: const ScanResult(
              processed: 3,
              skipped: 0,
              removed: 0,
              cancelled: true,
              cancelCause: ScanCancelCause.interrupted)));
      await tester.pumpWidget(_bar(fake));
      await tester.pumpAndSettle();
      expect(find.text('扫描已取消，库可能不完整'), findsOneWidget);
      expect(find.text('继续扫描'), findsOneWidget);
      await tester.tap(find.text('继续扫描'));
      await tester.pump();
      expect(fake.scanCalls, [false]);
    });

    testWidgets('首扫准备期取消 + hasLibrary 未知/为 true 仍给续扫；真切空库保持引导',
        (tester) async {
      const beforeStart = ScanResult(
          processed: 0,
          skipped: 0,
          removed: 0,
          cancelled: true,
          cancelCause: ScanCancelCause.cancelledBeforeStart);
      for (final lib in <bool?>[null, true]) {
        final fake = _MutableIngest(IngestState(
          reconciled: true,
          phase: IngestPhase.done,
          hasLibrary: lib,
          lastResult: beforeStart,
        ));
        final container = ProviderContainer(overrides: [
          ingestControllerProvider.overrideWith(() => fake),
        ]);
        addTearDown(container.dispose);
        await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
        ));
        await tester.pumpAndSettle();
        expect(find.text('继续扫描'), findsOneWidget,
            reason: 'hasLibrary=$lib 时取消的扫描也应有续扫出口');
      }
      final fresh = ProviderContainer(overrides: [
        ingestControllerProvider.overrideWith(() => _MutableIngest(
            const IngestState(
                reconciled: true,
                phase: IngestPhase.idle,
                hasLibrary: false))),
      ]);
      addTearDown(fresh.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: fresh,
        child: const MaterialApp(home: Scaffold(body: IngestStatusBar())),
      ));
      await tester.pumpAndSettle();
      expect(find.text('扫描'), findsOneWidget);
      expect(find.text('继续扫描'), findsNothing);
    });
  });
}

class _NoopPipeline extends PipelineController {
  @override
  PipelineState build() => const PipelineState();
}
