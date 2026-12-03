/// S3① 增量指派活图门锁（review-fix-1 L1）：软删照片与孤儿向量都无活
/// photo_meta 行，必须既不进 todo、也不虚增载体缺向量诊断计数。
/// 观测面=管线增量阶段的 debugPrint + 落库成员，不改阈值/簇来源表。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async =>
      const [];
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

class _OcrVecDone extends OcrVecController {
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {}
}

class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = <String>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
    logs.clear();
  });

  tearDown(() {
    PipelineController.resetStartupGate();
  });

  test('软删照片与孤儿向量不进增量 todo、不增缺向量诊断', () async {
    final tmp = Directory.systemTemp.createTempSync('incremental_live_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    for (final id in ['live', 'dead']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: id,
        sha256: 's-$id',
        modality: MediaModality.photo,
        kind: 'video',
        carrier: 'doc',
        thumbPath: thumb.path,
      ));
    }
    db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'dead'");
    // doc 载体有向量但缺全文向量：修复前三条都会记 docNoVec++，软删/孤儿
    // 两条无活 meta 行本该整个跳过。向量在下方按生产维度写入。
    // 写实指纹与既有簇，令增量走 assignIncremental 而非全量重聚分支。
    // 视觉向量维度必须对齐生产 1152，否则本地 tag 分类会越界。
    final dim = 1152;
    for (final id in ['live', 'dead', 'orphan']) {
      db.visualVec.upsert(id, Float32List.fromList(List.filled(dim, 0.5)));
    }
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at, embed_fp) "
        "VALUES ('c0001', 1, ?, 0, 0, ?)", [
      Float32List.fromList(List.filled(dim, 1.0)).buffer.asUint8List(),
      '${'TongyiPlus'}|c|$dim',
    ]);
    db.photoMeta.upsert(PhotoMeta(
      id: 'anchor', path: 'anchor', sha256: 's-anchor',
      modality: MediaModality.photo, kind: 'video', carrier: 'doc',
      thumbPath: thumb.path,
    ));
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('anchor', 'c0001', 0.1)");

    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(c.dispose);

    final notifier = c.read(pipelineControllerProvider.notifier);
    notifier.debugDiagnoseLineSink = logs.add;
    await notifier.runIfNeeded();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final diag = logs.where((l) => l.contains('载体已判但向量缺位')).toList();
    expect(diag, isNotEmpty, reason: '增量指派阶段必须跑到载体门');
    expect(diag.every((l) => l.contains('doc=1')), isTrue,
        reason: '每次诊断都只计活照片，软删与孤儿向量全跳过（修复前 doc=3）');
    expect(db.clusterDao.loadMembership().containsKey('dead'), isFalse,
        reason: '软删照片不被增量指派写回簇');
    expect(db.clusterDao.loadMembership().containsKey('orphan'), isFalse,
        reason: '孤儿向量无活 meta 行，不进入簇');
    expect(diag.single, contains('doc=1'),
        reason: '活照片仍被计入载体门（修复前后都在，证明活门没误伤它）');
  });
}
