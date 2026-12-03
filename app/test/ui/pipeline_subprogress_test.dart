/// T6 长阶段段内进度（计数 + 已用秒数）：
/// ① 无计数段只显示「已用 Ns」不出现 0/0；② evtidx 批回调逐批递增；
/// ③ 失败终态 provider 归 null（不再计时）且 UI 文案全中文；
/// ④ 既有 UI 测试零改绿（由本批门禁全量承担）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/events/event_index_service.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/db_kit.dart';

class _FakeEmbedder implements EmbeddingClient {
  final batches = <int>[];

  @override
  Future<Float32List> embedOne(File thumb) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<Float32List> embedText(String text) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async {
    batches.add(texts.length);
    return [for (final _ in texts) Float32List(AppConfig.embeddingDim)];
  }
  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async => const [];
}

class _EnrichBoom extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    throw StateError('boom for T6 failure test');
  }
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('① 无计数段只显示已用秒数，绝不写假 0/0', () {
    const sub = StageSubProgress(label: '粗筛去重', elapsedSec: 7);
    expect(sub.toString(), '本段：已用 7s');
    expect(sub.toString().contains('0/0'), isFalse);
    final counted = StageSubProgress(
        label: '事件索引', done: 16, total: 32, elapsedSec: 3);
    expect(counted.toString(), '本段：16/32 · 已用 3s');
    // 总数 0 也归到「只显示耗时」分支。
    expect(
        StageSubProgress(label: 'x', done: 0, total: 0, elapsedSec: 1)
            .toString(),
        '本段：已用 1s');
  });

  test('② evtidx 每 16 条批后回调，单调递增且不超总数', () async {
    final db = tempDb();
    for (var i = 0; i < 20; i++) {
      db.db.execute(
          "INSERT INTO photo_meta(id, path, sha256, modality, deleted, created_at) "
          "VALUES ('p$i', 'p', 's', 'photo', 0, 0)");
      db.db.execute(
          "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
          "VALUES ('c$i', '簇$i', 1, x'00000000', 1, 0)");
    }
    final progress = <(int, int)>[];
    final n = await EventIndexService(db, _FakeEmbedder()).rebuild(
        onProgress: (done, total) => progress.add((done, total)));
    expect(n, 20);
    expect(progress, [(16, 20), (20, 20)]);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i].$1, greaterThan(progress[i - 1].$1));
      expect(progress[i].$1, lessThanOrEqualTo(progress[i].$2));
    }
  });

  test('③ 失败终态 provider 归 null（不再计时），中文 UI 行锁存在', () async {
    final db = tempDb();
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.visualVec.upsert('p1', Float32List.fromList(List.filled(1152, 0.1)));
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      enrichControllerProvider.overrideWith(() => _EnrichBoom()),
      eventControllerProvider.overrideWith(() => _EventDone()),
    ]);
    addTearDown(c.dispose);
    await c.read(pipelineControllerProvider.notifier).runIfNeeded();
    expect(c.read(pipelineStageSubProgressProvider), isNull,
        reason: 'error 终态不再广播段内耗时');

    final statusSrc =
        File('lib/ui/widgets/ingest_status_bar.dart').readAsStringSync();
    final settingsSrc = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(statusSrc, contains("pipelineStageSubProgressProvider"));
    expect(settingsSrc, contains("pipelineStageSubProgressProvider"));
    expect(StageSubProgress(label: '整理', elapsedSec: 1).toString(),
        contains('已用'), reason: '文案中文');
  });
}
