/// L1(c) 云端聚类回落诊断：与 T7 同一 SP 键/同一 FIFO 上限，文案脱敏。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ProviderContainer makeContainer() => ProviderContainer(
    overrides: [appDatabaseProvider.overrideWith((ref) async => tempDb())],
  );

  test(
    'recordClusterFallback：403 鉴权 / 503 超预算 / 400 缓存未命中 / 0 超时文案精确',
    () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);
      notifier.resetClusterDiagFlagForTest();
      notifier.resetClusterDiagFlagForTest();
      notifier.recordClusterFallback(403, '鉴权');
      notifier.resetClusterDiagFlagForTest();
      notifier.recordClusterFallback(503, '超预算');
      notifier.resetClusterDiagFlagForTest();
      notifier.recordClusterFallback(400, '缓存未命中');
      notifier.resetClusterDiagFlagForTest();
      notifier.recordClusterFallback(0, '超时');
    await Future<void>.delayed(const Duration(milliseconds: 30));
      final errors = await notifier.readRecentErrors();
      expect(errors.map((e) => e['reason']).toList(), [
        '云端聚类回落：HTTP 403 (鉴权)→本机',
        '云端聚类回落：HTTP 503 (超预算)→本机',
        '云端聚类回落：HTTP 400 (缓存未命中)→本机',
        '云端聚类回落：超时→本机',
      ]);
      for (final e in errors) {
        expect(e['stage'], 'cluster');
        expect(e.keys.toSet(), {'stage', 'reason', 'at'});
        final text = jsonEncode(e);
        expect(text.contains('http'), isFalse);
        expect(text.contains('token'), isFalse);
      }
    },
  );

  test('FIFO：超过 _recentErrorsMax 后最早的回落条目被截掉', () async {
    SharedPreferences.setMockInitialValues({});
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    for (var i = 1; i <= 8; i++) {
      notifier.resetClusterDiagFlagForTest();
      notifier.resetClusterDiagFlagForTest();
      notifier.recordClusterFallback(403, '鉴权');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final errors = await notifier.readRecentErrors();
    expect(errors.length, 5);
    expect(errors.every((e) => e['stage'] == 'cluster'), isTrue);
  });

  test(
    '四调用点接线 + 无反向 import：onFallback 恰四处、cluster_controller 不引用 pipeline',
    () {
      final pipeline = File('lib/features/pipeline/pipeline_controller.dart')
          .readAsStringSync();
      final controller = File('lib/features/classify/cluster_controller.dart')
          .readAsStringSync();
      final hits = 'onFallback: recordClusterFallback'
          .allMatches(pipeline)
          .length;
      expect(hits, 4, reason: '四个生产调用点必须传回调，新增/漏传都需同步本锁');
      expect(
        pipeline.contains('reclusterWith' 'Fallback'),
        isFalse,
        reason: '兄弟入口已被合并，五份 lane 外 fake 必须能拦到调用',
      );
      const token = 'reclusterWith' 'Fallback';
      for (final root in ['lib', 'test']) {
        final hits = <String>[];
        for (final file in Directory(root).listSync(recursive: true)) {
          if (file is File &&
              file.path.endsWith('.dart') &&
              file.readAsStringSync().contains(token)) {
            hits.add(file.path);
          }
        }
        expect(hits, isEmpty, reason: '$root 中不得残留兄弟入口：${hits.join(',')}');
      }
      final mainFile = File('lib/main.dart').readAsStringSync();
      expect(mainFile.contains('.recluster()'), isTrue,
          reason: 'main.dart 调试缝仍以无参形式调用');
      expect(mainFile.contains('.recluster(onFallback:'), isFalse,
          reason: 'main.dart 调试缝不得传诊断回调');
      expect(
        controller.contains("import '../pipeline/pipeline_controller.dart'"),
        isFalse,
        reason: 'pipeline_controller 已 import cluster_controller，反向调用成环',
      );
      expect(
        controller.contains('SharedPreferences'),
        isFalse,
        reason: 'cluster_controller 自身不写 SP，诊断由 pipeline 侧记录',
      );
    },
  );
  _l2FailureAccountingTests();
}

/// L2 双 flag 失败记账锁：诊断环每轮至多一条 cluster，failCount 独立。
void _l2FailureAccountingTests() {
  ProviderContainer makeContainer() => ProviderContainer(
    overrides: [appDatabaseProvider.overrideWith((ref) async => tempDb())],
  );

  Future<int> failCount(ProviderContainer c) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('pipeline_stage_checkpoint');
    if (raw == null) return 0;
    final m = jsonDecode(raw);
    return (m['failCount'] as num?)?.toInt() ?? 0;
  }

  test('(a) 同轮两次 cluster 回落只留一条诊断，不增加 failCount', () async {
    SharedPreferences.setMockInitialValues({});
    final c = makeContainer();
    addTearDown(c.dispose);
    final n = c.read(pipelineControllerProvider.notifier);
    n.recordClusterFallback(0, '内存预算不足');
    n.recordClusterFallback(0, '内存预算不足');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await n.readRecentErrors();
    expect(errors.length, 1);
    expect(errors.single['reason'], contains('内存预算不足'));
    expect(await failCount(c), 0);
  });

  test('(b) 非 cluster 阶段失败仍追加通用诊断', () async {
    SharedPreferences.setMockInitialValues({});
    final c = makeContainer();
    addTearDown(c.dispose);
    final n = c.read(pipelineControllerProvider.notifier);
    n.recordClusterFallback(0, '内存预算不足');
    n.recordFailureForTest('naming');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await n.readRecentErrors();
    expect(errors.map((e) => e['stage']), ['cluster', 'naming']);
  });

  test('(c) 先入队 recluster 失败、后同步回落：诊断恰一条，failCount +1', () async {
    SharedPreferences.setMockInitialValues({});
    final c = makeContainer();
    addTearDown(c.dispose);
    final n = c.read(pipelineControllerProvider.notifier);
    n.recordFailureForTest('recluster');
    n.recordClusterFallback(0, '内存预算不足');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await n.readRecentErrors();
    expect(errors.length, 1);
    expect(errors.single['stage'], 'cluster');
    expect(await failCount(c), 1);
  });

  test('(d) 非 cluster 阶段通用诊断不会被同轮 cluster flag 吞掉', () async {
    SharedPreferences.setMockInitialValues({});
    final c = makeContainer();
    addTearDown(c.dispose);
    final n = c.read(pipelineControllerProvider.notifier);
    n.recordClusterFallback(0, '内存预算不足');
    n.recordFailureForTest('recluster');
    n.recordFailureForTest('evtidx');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await n.readRecentErrors();
    expect(errors.map((e) => e['stage']), ['cluster', 'evtidx']);
  });
}
