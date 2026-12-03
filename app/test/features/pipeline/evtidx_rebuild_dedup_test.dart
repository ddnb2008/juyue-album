/// T1（审计 c01）事件索引重建去重：A2 中间排水不再做权威重建，尾段恰好
/// 一次；挂起/异常早退时 run 级 finally 补一次；本地档不出站。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/classify/cluster_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

class _EnrichDrain extends EnrichController {
  _EnrichDrain({this.forceBatches = 0});

  final int forceBatches;

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    for (var i = 0; i < forceBatches; i++) {
      onBatchDone?.call();
    }
    return const [];
  }
}

class _EnrichBoom extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    throw StateError('enrich boom for T1 early exit');
  }
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

class _ClusterNoop extends ClusterController {
  @override
  Future<bool> recluster({ClusterFallback? onFallback}) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = tempDb();
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  File makeThumb() {
    final tmp = Directory.systemTemp.createTempSync('evtidx_rebuild_dedup_test');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    return thumb;
  }

  void seedPhoto() {
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: makeThumb().path));
    db.visualVec.upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    db.photoMeta
        .saveDirRoute(dirName: 'Camera', route: '', conf: 0.0, src: 'pass');
  }

  ProviderContainer makeContainer({
    EnrichController? enrich,
    String activeMode = 'cloud',
  }) {
    SharedPreferences.setMockInitialValues({
      'active_mode': activeMode,
      'recluster_state': '{"v":2,"c":0}',
    });
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(
          () => enrich ?? _EnrichDrain(forceBatches: 4)),
      eventControllerProvider.overrideWith(() => _EventDone()),
      clusterControllerProvider.overrideWith(() => _ClusterNoop()),
    ]);
  }

  test('① 正常 run：A2 多次排水也只尾段重建一次', () async {
    seedPhoto();
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    var rebuilds = 0;
    notifier.debugEvtidxRebuild = () async {
      rebuilds++;
    };

    expect(await notifier.runIfNeeded(), isTrue);
    expect(rebuilds, 1, reason: 'A2 中间态被延迟，尾段唯一权威重建');
  });

  test('② 异常早退：run 级 finally 补建恰一次', () async {
    seedPhoto();
    final c = makeContainer(enrich: _EnrichBoom());
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    var rebuilds = 0;
    notifier.debugEvtidxRebuild = () async {
      rebuilds++;
    };

    await notifier.runIfNeeded();
    expect(rebuilds, 1, reason: 'enrich 整批挂时尾段未达，finally 补一次');
  });

  test('③ 内容真变化时仍执行重建（spy 调用即证明 freshest path 未被跳过）',
      () async {
    seedPhoto();
    final c = makeContainer(enrich: _EnrichDrain(forceBatches: 9));
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final stages = <String>[];
    notifier.debugEvtidxRebuild = () async {
      stages.add('rebuild');
    };

    // 9 条 drain → 3 轮 phase 轮转（含两次 evtidx phase），仍只尾段一次。
    expect(await notifier.runIfNeeded(), isTrue);
    expect(stages, ['rebuild']);
  });

  test('④ 本地档：尾段与兜底都不出站', () async {
    // 本地档 DB 文件名由 ActiveModePrefs.dbFileName 决定
    // （album_local_egg2.db），用错名字会在库门被挡、测不到 N2 出口门。
    final tmp = Directory.systemTemp.createTempSync('evtidx_rebuild_local');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final localDb = AppDatabase.openAt(File('${tmp.path}/album_local_egg2.db'));
    addTearDown(() => localDb.close());
    localDb.photoMeta.upsert(testPhotoMeta('p1', thumbPath: makeThumb().path));
    localDb.visualVec
        .upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));

    SharedPreferences.setMockInitialValues({
      'active_mode': 'local',
      'recluster_state': '{"v":2,"c":0}',
    });
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => localDb),
      enrichControllerProvider.overrideWith(() => _EnrichBoom()),
      eventControllerProvider.overrideWith(() => _EventDone()),
      clusterControllerProvider.overrideWith(() => _ClusterNoop()),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    var rebuilds = 0;
    notifier.debugEvtidxRebuild = () async {
      rebuilds++;
    };

    await notifier.runIfNeeded();
    expect(rebuilds, 0, reason: '本地档禁止 Tongyi 云嵌入（N2 门）');
  });
}
