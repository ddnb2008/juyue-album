/// T5（审计 c10）删除公共尾段重复的 modality 全量 derive：
/// 锁两条生产路径在删掉尾段 recompute 后 derive 结果仍正确（真行为测试），
/// 并用源级锁防止/recover 重复调用复辟。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/cluster_controller.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

class _EnrichNoop extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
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
    final tmp =
        Directory.systemTemp.createTempSync('modality_single_recompute_test');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    return thumb;
  }

  ProviderContainer makeContainer() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(() => _EnrichNoop()),
      eventControllerProvider.overrideWith(() => _EventDone()),
      clusterControllerProvider.overrideWith(() => _ClusterNoop()),
    ]);
  }

  test('① 云档一轮后 modality derive 仍生效（删尾段重复不伤结果）', () async {
    final m = testPhotoMeta('p1', thumbPath: makeThumb().path);
    db.photoMeta.upsert(m);
    db.visualVec.upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    db.photoMeta
        .saveDirRoute(dirName: 'Camera', route: '', conf: 0.0, src: 'pass');
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    expect(await notifier.runIfNeeded(), isTrue);
    final after = db.photoMeta.listAll().single;
    expect(after.modality, MediaModality.photo,
        reason: 'common tail 不再 derive，前段 derive 必须仍把 modality 落对');
    expect(after.mediaSource, MediaSource.camera);
  });

  test('② 源级锁：modality 阶段无重复 recompute；前置两调用点保留', () {
    final src =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    final stage = src.indexOf("_beginStage('modality');");
    expect(stage, greaterThan(0));
    final naming = src.indexOf("_beginStage('naming');", stage);
    expect(naming, greaterThan(stage));
    final between = src.substring(stage, naming);
    expect(between.contains('recomputeModalityAll('), isFalse,
        reason: '公共尾段 modality 阶段不得再跑一次全量 derive');

    // 必要两处仍在：本地分支 carrier 前置 + _classifyTagsLocal 内 derive。
    final all = 'recomputeModalityAll('.allMatches(src).map((e) => e.start).toList();
    expect(all.length, 2, reason: '只保留两处必要的 derive 调用点');
    expect(all.any((p) => p < stage), isTrue, reason: '本地分支前置 derive 保留');
    expect(all.any((p) => p > naming), isTrue,
        reason: '_classifyTagsLocal 内 derive 保留');
  });
}
