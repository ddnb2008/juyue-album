// 模式出口门（#216/N2，2026-11-13）：本地档下管线共享尾段不得跑云命名
// （L1-L3 云端 LLM + L4 VLM 上传缩略图+OCR）与云事件索引（Tongyi 云嵌入）。
// 进程内切档当轮（「重启后生效」绊线）同样不得借共享尾段出站——此前
// enrich 被绊线拒了，尾段照跑，命名/索引继续触发云端请求。
// 行为探针=nameUnnamedClusters 调用计数；源级锁沿用仓库既有 idiom
// （fixb_wiring_source_lock_test.dart）。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// 偏好平台故障注入沿用现有传递依赖。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

class _EnrichGated extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    state = state.copyWith(phase: EnrichPhase.gated);
    return <String>[];
  }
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

/// 出站探针：nameUnnamedClusters 一旦被调用，即说明本地档跑到了云 VLM 命名
/// （真实实现会把簇代表缩略图+OCR 文本发云端 MaaS）。
class _VlmSpy extends EventVlmController {
  _VlmSpy(super.ref);

  int calls = 0;

  @override
  Future<(int, int)> nameUnnamedClusters() async {
    calls++;
    return (0, 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      // 本地档：走 local branch，随后落入共享尾段（门就设在尾段）。
      'active_mode': 'local',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
  });

  tearDown(PipelineController.resetStartupGate);

  test('本地档：共享尾段不得触发云命名（VLM 探针零调用）', () async {
    final tmp = Directory.systemTemp.createTempSync('mode_tail_gate_');
    final db = AppDatabase.openAt(File('${tmp.path}/album_local_egg2.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    // 3 张未名簇成员（零 tag 零 OCR → 命名分流必落 L4 VLM 兜底；
    // nameAll 对 vlm 路由零 HTTP，探针是唯一的出站观测点）。
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p$i',
        path: 'p$i',
        sha256: 's$i',
        modality: MediaModality.photo,
        thumbPath: thumb.path,
      ));
    }
    // B3-T8：fixture 带非空指纹（3 张未名合成成员），避免与本机档指纹缺席
    // 预检门冲突；本用例只验本地档尾段零云出站，不验回填。
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at, embed_fp) "
        "VALUES ('c0001', 3, X'00000000', 0, 0, 'TongyiPlus|c|4')");
    for (var i = 1; i <= 3; i++) {
      db.db.execute(
          "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p$i', 'c0001', 0.1)");
    }

    final spies = <_VlmSpy>[];
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichGated.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
      eventVlmControllerProvider.overrideWith((ref) {
        final spy = _VlmSpy(ref);
        spies.add(spy);
        return spy;
      }),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.runIfNeeded();

    expect(spies.fold<int>(0, (acc, s) => acc + s.calls), 0,
        reason: '本地档共享尾段不得跑云 VLM 命名（#216：自动云上传）');
    expect(db.clusterDao.listAll().first.name, isNull,
        reason: '本地档不落云端命名结果，簇保持未名（用户/助手可手动命名）');
  });

  test('N2：云库已缓存后翻本地档，管线拒绝旧库且不修改任何行', () async {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    final tmp = Directory.systemTemp.createTempSync('cached_mode_db_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    db.photoMeta.upsert(const PhotoMeta(
      id: 'mode_guard_photo',
      path: '/fixture/photo.jpg',
      fileName: 'IMG_20260101_010203.jpg',
      sha256: 'mode_guard_sha',
      modality: MediaModality.photo,
    ));
    var enrichCalls = 0;
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(() => _EnrichCounter(() => enrichCalls++)),
    ]);
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });
    expect(await c.read(appDatabaseProvider.future), same(db));
    final before = db.db.select('SELECT * FROM photo_meta').map((r) => Map.of(r)).toList();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('active_mode', 'local');
    final notifier = c.read(pipelineControllerProvider.notifier);
    expect(await notifier.runIfNeeded(), isFalse);
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.error, contains('模式已切换'));
    expect(enrichCalls, 0);
    expect(db.db.select('SELECT * FROM photo_meta').map((r) => Map.of(r)).toList(), before,
        reason: '绊线必须先于文件名回填与其他库写入');
    expect(prefs.getString('pipeline_stage_checkpoint'), isNull);
  });

  test('N2：云库已缓存而偏好读取失败，管线零出站并拒绝旧库', () async {
    final tmp = Directory.systemTemp.createTempSync('mode_prefs_fail_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    var enrichCalls = 0;
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(() => _EnrichCounter(() => enrichCalls++)),
    ]);
    expect(await c.read(appDatabaseProvider.future), same(db));
    final platform = SharedPreferencesStorePlatform.instance;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _ReadFailureStore();
    addTearDown(() {
      c.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
      SharedPreferencesStorePlatform.instance = platform;
      SharedPreferences.resetStatic();
    });
    final notifier = c.read(pipelineControllerProvider.notifier);
    expect(await notifier.runIfNeeded(), isFalse);
    expect(notifier.state.phase, PipelinePhase.error);
    expect(notifier.state.error, contains('模式已切换'));
    expect(db.db.select('SELECT * FROM photo_meta').map((r) => Map.of(r)).toList(), isEmpty,
        reason: '偏好不可读时拒绝旧云库，不落任何回填');
    expect(enrichCalls, 0);
  });

  test('源级锁：共享尾段的云命名与云事件索引必须带本地档门', () {
    final src =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    final naming = src.indexOf("_beginStage('naming');");
    expect(naming, greaterThanOrEqualTo(0), reason: '尾段 naming 阶段必须存在');
    final namingGate = src.indexOf('if (!activeLocal) {', naming);
    final namingCall = src.indexOf('await _runNamingService();', namingGate);
    expect(namingGate, greaterThan(naming),
        reason: '云命名（L1-L3 LLM + L4 VLM）前必须有本地档门（#216/N2）');
    expect(namingCall, greaterThan(namingGate), reason: '_runNamingService 必须在门内');

    final evtidx = src.indexOf("_beginStage('evtidx');");
    expect(evtidx, greaterThan(naming));
    final evtGate = src.indexOf('if (!activeLocal) {', evtidx);
    // T1：重建调用收敛到 _rebuildEventIndexOnce 助手（助手体内仍直接调
    // EventIndexService.rebuild）；锁改为「门内调助手 + 助手体内真调服务」。
    final evtCall = src.indexOf('_rebuildEventIndexOnce(finalChance: false)', evtGate);
    expect(evtGate, greaterThan(evtidx),
        reason: '云事件索引（Tongyi 嵌入出站）前必须有本地档门（N2）');
    expect(evtCall, greaterThan(evtGate), reason: 'EventIndexService 重建必须在门内');
    final helper = src.indexOf('Future<void> _rebuildEventIndexOnce(');
    final svcCall = src.indexOf('EventIndexService(db, TongyiEmbeddingClient())', helper);
    expect(svcCall, greaterThan(helper), reason: '助手体内必须真重建事件索引');
    final rebuildCall = src.indexOf('.rebuild(', svcCall);
    expect(rebuildCall, greaterThan(svcCall), reason: '必须调 rebuild 而非只构造服务');
  });
}

class _EnrichCounter extends EnrichController {
  _EnrichCounter(this.onStart);
  final void Function() onStart;

  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) async {
    onStart();
    return [];
  }
}

class _ReadFailureStore extends InMemorySharedPreferencesStore {
  _ReadFailureStore() : super.withData({});

  @override
  Future<Map<String, Object>> getAll() async => throw StateError('偏好读取失败');
}
