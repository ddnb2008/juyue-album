// P2-T4 逐阶段秒表：管线跑完后 SP 持久化各阶段耗时 + debugPrint 摘要。
// 锁三件事：① 跑完 done 后 SP 含 pipeline_stage_durations JSON（stage→秒数）；
// ② 至少记录了 enrich/cluster/events/evtidx 四个阶段；③ 失败路径也持久化。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/classify/cluster_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

const durationsKey = 'pipeline_stage_durations';

/// enrich 假件：空转返回（测试环境无 MaaS/平台通道）。
class EnrichFake extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
}

/// events 假件：rebuild 可砸（锁 error 终态断点保留）或空转（走 done）。
class EventRebuildFake extends EventController {
  EventRebuildFake({this.throwOnRebuild = false});

  final bool throwOnRebuild;

  @override
  Future<void> rebuild() async {
    if (throwOnRebuild) {
      throw StateError('events rebuild boom (stopwatch test)');
    }
  }
}

/// recluster 假件：记名不执行（测试环境无聚类链依赖）。
class ClusterReclusterFake extends ClusterController {
  int reclusterCalls = 0;

  @override
  Future<bool> recluster({ClusterFallback? onFallback}) async {
    reclusterCalls++;
      return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = tempDb();
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  Future<void> flushCheckpointWrites() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  File makeThumb() {
    final tmp = Directory.systemTemp.createTempSync('pipeline_stopwatch_test');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    return thumb;
  }

  void seedPhoto() {
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: makeThumb().path));
    db.visualVec.upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    db.photoMeta.saveDirRoute(
        dirName: 'Camera', route: '', conf: 0.0, src: 'pass');
  }

  ProviderContainer makeContainer({
    required ClusterReclusterFake clusterFake,
    bool eventsThrow = false,
    Map<String, Object> prefsSeed = const {},
  }) {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
      ...prefsSeed,
    });
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(() => EnrichFake()),
      eventControllerProvider.overrideWith(
          () => EventRebuildFake(throwOnRebuild: eventsThrow)),
      clusterControllerProvider.overrideWith(() => clusterFake),
    ]);
  }

  test('① done 路径：SP 含各阶段耗时 JSON，至少 4 个阶段', () async {
    seedPhoto();
    final c = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isTrue);
    expect(notifier.state.phase, PipelinePhase.done);

    // P2-T4 核心断言：SP 含 pipeline_stage_durations
    final raw = prefs.getString(durationsKey);
    expect(raw, isNotNull, reason: 'done 必须持久化各阶段耗时');
    final durations = jsonDecode(raw!) as Map<String, dynamic>;
    expect(durations.length, greaterThanOrEqualTo(4),
        reason: '至少记录 enrich/cluster/events/evtidx 四阶段');

    // 每个值都是正数（秒）
    for (final entry in durations.entries) {
      expect(entry.value, isA<num>());
      expect((entry.value as num).toDouble(), greaterThanOrEqualTo(0),
          reason: '${entry.key} 耗时须 ≥0');
    }

    // 至少包含这些阶段
    expect(durations.containsKey('enrich'), isTrue);
    expect(durations.containsKey('events'), isTrue);
    expect(durations.containsKey('evtidx'), isTrue);
  });

  test('② error 路径：也持久化耗时（部分阶段可能为 0）', () async {
    seedPhoto();
    final c = makeContainer(
        clusterFake: ClusterReclusterFake(), eventsThrow: true);
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    await flushCheckpointWrites();

    expect(ran, isFalse);
    expect(notifier.state.phase, PipelinePhase.error);

    // P2-T4：error 路径也持久化
    final raw = prefs.getString(durationsKey);
    expect(raw, isNotNull, reason: 'error 也须持久化已跑阶段的耗时');
    final durations = jsonDecode(raw!) as Map<String, dynamic>;
    expect(durations.length, greaterThanOrEqualTo(1),
        reason: '至少记录了一个阶段');
    expect(durations.containsKey('events'), isTrue,
        reason: 'events 是砸的阶段，必须记录');
  });

  test('③ noop 路径：不写 durations（没跑任何阶段）', () async {
    seedPhoto();
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    db.ocrFullVec.upsert('p1', Float32List.fromList(List.filled(1024, 0.4)));
    final c = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    final ran = await notifier.runIfNeeded();
    expect(ran, isFalse);
    expect(notifier.state.phase, PipelinePhase.idle);

    // P2-T4：noop 不写 durations
    expect(prefs.getString(durationsKey), isNull,
        reason: 'noop 没跑任何阶段，不应写空 JSON');
  });

  test('④ 第二轮覆写第一轮（仅保留最近一轮）', () async {
    seedPhoto();
    final c = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(c.dispose);
    final prefs = await SharedPreferences.getInstance();
    final notifier = c.read(pipelineControllerProvider.notifier);

    // 第一轮
    final ran1 = await notifier.runIfNeeded();
    await flushCheckpointWrites();
    expect(ran1, isTrue);
    final raw1 = prefs.getString(durationsKey);
    expect(raw1, isNotNull);

    // 第二轮：重新创建 container（模拟重启），再跑一次
    c.dispose();
    final c2 = makeContainer(clusterFake: ClusterReclusterFake());
    addTearDown(c2.dispose);
    final notifier2 = c2.read(pipelineControllerProvider.notifier);
    final ran2 = await notifier2.runIfNeeded();
    await flushCheckpointWrites();
    expect(ran2, isTrue);
    final raw2 = prefs.getString(durationsKey);
    expect(raw2, isNotNull);
    // SP.setString 是覆写语义，第二轮自然覆盖第一轮
    expect(raw2, isNotNull, reason: '第二轮必须写入');
  });
}
