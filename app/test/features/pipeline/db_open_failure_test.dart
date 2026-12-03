/// E25 探针裁定的回归锁（2026-11-10）：库打不开时管线入口必须落 error 相位，
/// 不得把 DatabaseOpenException 抛给调用方。
///
/// 缺陷原状：`runIfNeeded` 的外层 try 只有 finally 没有 catch（内层 catch 从
/// 第 415 行的 try 才开始配对），所以 DB provider 的 `await` 一旦抛错就整个
/// 逃出函数——相册页与回前台钩子都拿不到返回，用户看不到任何失败迹象（T10
/// 的失败横幅也因 phase 从未变 error 而永远不出现）。reenrich / reface 更是
/// 把自己的 DB 读取放在任何 try 之外。
///
/// 修法：三条入口统一走 `_tryOpenDb()`，把可预期的打开失败转成一条正常失败
/// 路径（phase=error + 可读日志）。本文件锁的正是「不逃逸 + 落 error」。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;

/// 只在 `build()` 里抛错的 DB provider：模拟库文件损坏/迁移失败。
/// 用 Future.error 形态（真 provider 是异步失败，不是同步 throw）。
final _failingDbProvider = appDatabaseProvider.overrideWith(
  (ref) async => throw DatabaseOpenException(
    Exception('probe injected'),
    '探针注入：库打不开',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('runIfNeeded：库打不开 → 不抛异常、返回 false、落 error 相位', () async {
    final container = ProviderContainer(overrides: [_failingDbProvider]);
    addTearDown(container.dispose);

    final notifier = container.read(pipelineControllerProvider.notifier);

    // 关键断言一：不逃逸。此前这里会把 DatabaseOpenException 直接抛出来。
    var ran = true;
    try {
      ran = await notifier.runIfNeeded();
    } catch (e) {
      fail('库打不开时 runIfNeeded 把 $e 抛给了调用方（应落 error 相位并返回 false）');
    }

    expect(ran, isFalse, reason: '库打不开时本轮没有跑成');
    final phase = container.read(pipelineControllerProvider).phase;
    expect(phase, PipelinePhase.error,
        reason: '必须落 error 相位，否则 T10 的失败横幅永远不会出现');
  });

  test('reenrich：库打不开 → 不抛异常、返回带原因的四态字符串', () async {
    final container = ProviderContainer(overrides: [_failingDbProvider]);
    addTearDown(container.dispose);

    final notifier = container.read(pipelineControllerProvider.notifier);
    String result;
    try {
      result = await notifier.reenrich();
    } catch (e) {
      fail('库打不开时 reenrich 把 $e 抛给了调用方');
    }

    expect(result, startsWith('failed:'),
        reason: '四态回报（done/noop/failed/busy）里必须走 failed');
  });

  test('reface：库打不开 → 不抛异常、返回 failed', () async {
    final container = ProviderContainer(overrides: [_failingDbProvider]);
    addTearDown(container.dispose);

    final notifier = container.read(pipelineControllerProvider.notifier);
    String result;
    try {
      result = await notifier.reface();
    } catch (e) {
      fail('库打不开时 reface 把 $e 抛给了调用方');
    }

    expect(result, startsWith('failed:'));
  });

  test('_tryOpenDb error 态与 run 级 catch 同形：保留 stage/pending、清 startedAt',
      () async {
    final container = ProviderContainer(overrides: [_failingDbProvider]);
    addTearDown(container.dispose);

    final notifier = container.read(pipelineControllerProvider.notifier);
    // 预置带 pending 的状态：旧 _tryOpenDb 用全量构造丢 pending（sibling
    // catch 保留）——本条即锁「两处 error 写点形态一致」。
    notifier.state = const PipelineState(
        phase: PipelinePhase.idle, stage: 'enrich', pending: 7);

    final result = await notifier.reenrich();
    expect(result, startsWith('failed:'));

    final s = container.read(pipelineControllerProvider);
    expect(s.phase, PipelinePhase.error);
    expect(s.stage, 'enrich', reason: 'error 态保留出错前 stage');
    expect(s.pending, 7,
        reason: '_tryOpenDb 与 run 级 catch 同形：pending 不得被丢');
    expect(s.error, isNotNull, reason: 'error 原文必须保留（横幅/四态回报靠它）');
    expect(s.startedAt, isNull, reason: 'error 终态=未在运行（两处写点一致）');
  });
}
