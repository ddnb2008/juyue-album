// 模式门控制器级测试（#173/#216 修环补测，2026-11-13）：本地档下真实
// EventVlmController 的两个命名入口必须拒绝整条云端命名链——不构造 namer、
// 不发 nameEvent、缩略图/OCR 零出端（入口在构造 namer 前即返回，观察面=
// 拒绝态 + 簇名保持未名）。拒绝态用 localSkipped 诚实披露原因，不冒充失败。
// 管线共享尾段的档位门另见 test/features/pipeline/mode_tail_gate_test.dart
// （彼处用 spy 覆盖整个控制器，本文件打的是真实控制器的门）。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({'active_mode': 'local'});
    tmp = Directory.systemTemp.createTempSync('evlm_mode_gate_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    // 未名簇 c0001（3 名成员带 thumb）：若门失效，云端命名链会把代表
    // 缩略图+OCR 出端并落簇名；本地档下簇名必须保持 null。
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    for (var i = 1; i <= 3; i++) {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p$i',
        path: 'p$i',
        sha256: 's$i',
        modality: MediaModality.photo,
        thumbPath: thumb.path,
      ));
    }
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c0001', 3, X'00000000', 0, 0)");
    for (var i = 1; i <= 3; i++) {
      db.db.execute(
          "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p$i', 'c0001', 0.1)");
    }
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('本地档：设置页 renameAll 拒跑云端命名并诚实披露（#216）', () async {
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(c.dispose);

    await c.read(eventVlmControllerProvider.notifier).renameAll();

    final s = c.read(eventVlmControllerProvider);
    expect(s.localSkipped, isTrue, reason: '拒绝态必须落到 localSkipped');
    expect(s.phase, EventVlmPhase.idle, reason: '没有东西失败，不冒充 error');
    expect(eventVlmSubtitle(s), contains('本地模式不进行云端命名'));
    expect(db.clusterDao.listAll().first.name, isNull,
        reason: '零 nameEvent：簇保持未名（门在构造 namer 前即返回）');
  });

  /// 纯函数门：管线整轮 running 期间手动全量命名必须让路；早期阶段
  /// 随后也会进入 naming/events/evtidx 尾段，只拦尾段会留下重叠窗口。
  /// 空闲/完成/失败态不拦。
  test('管线运行中：renameAll 与管线互斥（sonnet 盲审①）', () {
    for (final stage in ['vectorize', 'naming', 'events', 'evtidx']) {
      expect(
          EventVlmController.pipelineBusy(
              PipelineState(phase: PipelinePhase.running, stage: stage)),
          isTrue);
    }
    expect(
        EventVlmController.pipelineBusy(
            const PipelineState(phase: PipelinePhase.done, stage: 'evtidx')),
        isFalse);
  });

  test('管线尾段运行中：renameAll 不触发另一轮命名（sonnet 盲审①）', () async {
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      pipelineControllerProvider.overrideWith(() => _BusyTailPipeline()),
    ]);
    addTearDown(c.dispose);

    await c.read(eventVlmControllerProvider.notifier).renameAll();

    final s = c.read(eventVlmControllerProvider);
    expect(s.phase, EventVlmPhase.idle,
        reason: '互斥门命中：不得写 running/终态，也不得调云端命名');
    expect(s.localSkipped, isFalse, reason: '这是互斥拒绝，不是本地档拒绝');
    expect(db.clusterDao.listAll().first.name, isNull);
  });

  test('本地档：管线入口 nameUnnamedClusters 返回 (0,0) 零命名（#216）', () async {
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(c.dispose);

    final r = await c.read(eventVlmControllerProvider.notifier)
        .nameUnnamedClusters();

    expect(r, (0, 0), reason: '本地档一个簇都不命名');
    expect(c.read(eventVlmControllerProvider).localSkipped, isTrue);
    expect(db.clusterDao.listAll().first.name, isNull,
        reason: '零 nameEvent：簇保持未名');
  });
}

/// 管线尾段运行中探针：仅构造一个非 Cloud 的 PipelineState，不跑真实管线。
class _BusyTailPipeline extends PipelineController {
  @override
  PipelineState build() =>
      const PipelineState(phase: PipelinePhase.running, stage: 'events');
}
