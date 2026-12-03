/// R2-5（handtest-r2 L2 车道）：dedup 软删链两层——
/// ① 页面：确认软删 → softDelete 收到选中集 + 页面级库版本 bump（网格
///    即时刷新链，recycle_bin 同款）+ 弹层自关；
/// ② 控制器：softDelete 修剪报告组（成员剔除已删 id、keep 被删时按
///    拉普拉斯方差重选、空组整组剔除）——页面 watch 本 state，列表随
///    软删即时刷新（B 镜补机制，否则已删缩略图仍挂在原组）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/dedup/dedup_controller.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;
import 'package:juyue_album/ui/pages/dedup_page.dart';

import '../../helpers/db_kit.dart';

/// 页面流夹具：done 态手造报告；scan 置空（initState 会触发），
/// softDelete 只记录不写库——页面契约（bump/清弹层）单独可断。
class _FakeDedup extends DedupController {
  _FakeDedup(this.initial);
  final DedupState initial;
  final List<List<String>> deletedCalls = [];

  @override
  DedupState build() => initial;

  @override
  Future<void> scan() async {}

  @override
  Future<void> softDelete(List<String> photoIds) async {
    deletedCalls.add(photoIds);
  }
}

void main() {
  // dedupScan 走 compute 隔离区：binding 先行初始化。
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('R2-5: dedup 软删确认 → softDelete 收到选中、库版本 bump、弹层自关',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('dedup_page_r25');
    final db = AppDatabase.openAt(File('${tmp.path}/a.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    db.photoMeta.upsert(testPhotoMeta('a1'));
    db.photoMeta.upsert(testPhotoMeta('a2'));

    final fake = _FakeDedup(const DedupState(
      phase: DedupPhase.done,
      progress: 1,
      report: DedupReport(
        dupGroups: [
          DupGroup(
              members: ['a1', 'a2'],
              keep: 'a1',
              lapVars: {'a1': 1.0, 'a2': 0.5}),
        ],
      ),
    ));
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      dedupControllerProvider.overrideWith(() => fake),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: DedupPage()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('重复'), findsOneWidget, reason: 'done 态组卡渲染');
    expect(container.read(libraryVersionProvider), 0);

    // 选中非 keep 成员（a2）：组卡内 GestureDetector 恰两个，末位=a2。
    final thumbs = find.descendant(
        of: find.byType(Card), matching: find.byType(GestureDetector));
    expect(thumbs, findsNWidgets(2));
    await tester.tap(thumbs.last);
    await tester.pump();

    expect(find.textContaining('软删选中 1 张'), findsOneWidget);
    await tester.tap(find.textContaining('软删选中 1 张'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('确认软删'), findsOneWidget);

    await tester.tap(find.text('删除'));
    // 软删链（pop→softDelete→bump→SnackBar）+ 弹层退出动画一次 settle。
    await tester.pumpAndSettle();

    expect(fake.deletedCalls, [
      ['a2']
    ], reason: 'softDelete 收到选中集（keep 不可选删）');
    expect(container.read(libraryVersionProvider), 1,
        reason: '软删落库后页面级 bump 库版本（网格即时刷新链）');
    expect(find.text('确认软删'), findsNothing, reason: '弹层自身已关');

    container.dispose();
  });

  testWidgets('S4/P5: 扫描态不确定进度文案；软删成功提示带回收站动作',
      (tester) async {
    final db = tempDb();
    final fake = _FakeDedup(const DedupState(phase: DedupPhase.scanning, progress: 0.42));
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
      dedupControllerProvider.overrideWith(() => fake),
    ]);
    addTearDown(container.dispose);
    // initState 的 scan() 回调在 fake 中为空实现，注入态不会被覆盖。
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: DedupPage()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('正在扫描照片，完成后显示重复与相似结果'), findsOneWidget);
    expect(find.textContaining('%'), findsNothing, reason: '假百分比不再上屏');
    final progress = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator).first);
    expect(progress.value, isNull, reason: '不确定进度');

    // done 态：选一张非 keep 成员删，成功条带「查看回收站」动作。
    fake.state = fake.initial.copyWith(
      phase: DedupPhase.done,
      progress: 1,
      report: DedupReport(dupGroups: [
        DupGroup(members: ['a1', 'a2'], keep: 'a1', lapVars: {'a1': 1.0, 'a2': 0.5}),
      ]),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final thumbs = find.descendant(
        of: find.byType(Card), matching: find.byType(GestureDetector));
    expect(thumbs, findsNWidgets(2), reason: 'done 态报告已渲染');
    await tester.tap(thumbs.last);
    await tester.pump();
    await tester.tap(find.textContaining('软删选中 1 张'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('删除'));
    // SnackBar 常驻 + 成功动作；定长推进避开下方常驻过滤 chip 的 settle 抖动。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('查看回收站'), findsOneWidget);
  });

  test('R2-5: softDelete 修剪报告——成员剔除/keep 重选/空组剔除/计数累计', () async {
    final db = tempDb();
    db.photoMeta.upsert(testPhotoMeta('p1').copyWith(phash: 0));
    db.photoMeta.upsert(testPhotoMeta('p2').copyWith(phash: 0));
    db.photoMeta.upsert(testPhotoMeta('p3').copyWith(phash: -1));
    db.photoMeta.upsert(testPhotoMeta('p4').copyWith(phash: -1));

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) => Future.value(db)),
    ]);
    addTearDown(container.dispose);
    final controller = container.read(dedupControllerProvider.notifier);
    await controller.scan();

    final before = controller.state.report!;
    expect(before.dupGroups.length, 2, reason: '同 phash 各聚一组');
    final gA = before.dupGroups.firstWhere((g) => g.members.contains('p1'));
    expect(gA.members, ['p1', 'p2']);
    expect(gA.keep, 'p1');
    final gB = before.dupGroups.firstWhere((g) => g.members.contains('p3'));
    expect(gB.members, ['p3', 'p4']);

    // 删 p1（keep）→ 组成员剔除已删、keep 按清晰度重选为 p2。
    await controller.softDelete(['p1']);
    var report = controller.state.report!;
    final gA2 = report.dupGroups.firstWhere((g) => g.members.contains('p2'));
    expect(gA2.members, ['p2']);
    expect(gA2.keep, 'p2', reason: 'keep 被软删时按拉普拉斯方差重选');
    expect(controller.state.deletedCount, 1);

    // 删 p2 → A 组空 → 整组剔除；B 组不受影响仍在。
    await controller.softDelete(['p2']);
    report = controller.state.report!;
    expect(report.dupGroups.where((g) => g.members.contains('p2')), isEmpty);
    expect(report.dupGroups.length, 1);

    // 删 p3+p4 → B 组空 → 报告组清空、累计计数 4。
    await controller.softDelete(['p3', 'p4']);
    report = controller.state.report!;
    expect(report.dupGroups, isEmpty);
    expect(controller.state.deletedCount, 4);

    container.dispose();
  });
}
