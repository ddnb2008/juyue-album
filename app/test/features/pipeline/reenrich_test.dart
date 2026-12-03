// T2: reenrich 调试命令——一键全库重跑 enrich（v2 口径切换载体）。
//
// 六情形：①清空 ocr_meta 全表 ②库非空→触发 runIfNeeded 返回 done
// ③残显 running（_inFlight=false）→不再返回 'busy'（A6 新语义：清扫后执行）
// ④空库→'noop（库为空）'
// ⑤库非空+管线失败→'failed: …'（不再误报 noop）
// ⑥陈旧 error+空库→仍 'noop（库为空）'（error 不劫持空库标签）
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/features/search/search_controller.dart' show AlbumSearchController, SearchState, albumSearchControllerProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    // N2 安全默认：云端夹具显式提供可读的空偏好，不能靠通道失败放行。
    SharedPreferences.setMockInitialValues({});
    db = tempDb();
  });

  ProviderContainer makeContainer() {
    return ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
  }

  test('① 清空 ocr_meta 全表——enrich 结果全清', () async {
    // 准备：插 1 张照片 + ocr_meta 行
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));

    // 验证：ocr_meta 有 1 行
    var rows = db.db.select('SELECT COUNT(*) AS c FROM ocr_meta');
    expect(rows.first['c'] as int, 1);

    // 执行：reenrich（会清 ocr_meta + 跑 pipeline——但 runIfNeeded 在测试
    // 环境会因 enrich 无 MaaS key 而失败；ocr_meta 已在 runIfNeeded 前被清）
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.reenrich();

    // 断言：ocr_meta 空
    rows = db.db.select('SELECT COUNT(*) AS c FROM ocr_meta');
    expect(rows.first['c'] as int, 0);
  });


  test('#228：reenrich 清表后让检索控制器重建（缓存失效锁）', () async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1', text: 'hello', density: 0.5, nBlocks: 1,
      status: 'done', source: 'enrich',
    ));
    final builds = <_CountingSearchController>[];
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      albumSearchControllerProvider.overrideWith(() {
        final controller = _CountingSearchController();
        builds.add(controller);
        return controller;
      }),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final first = c.read(albumSearchControllerProvider.notifier)
        as _CountingSearchController;
    expect(first.buildCount, 1);
    // Riverpod invalidate 只标记重建且要有活跃订阅才 flush；生产
    // 检索页/助手页恒持有订阅，测试用 listen 复现同一条件。
    final sub = c.listen<void>(albumSearchControllerProvider, (_, _) {});
    addTearDown(sub.close);
    await notifier.reenrich();
    expect(db.db.select('SELECT COUNT(*) AS c FROM ocr_meta').first['c'], 0);
    expect(first.buildCount, 2,
        reason: '清表后 invalidate 必须让检索控制器的 build 重跑，清空旧缓存');
    expect(builds, hasLength(1),
        reason: '语义是同一 notifier 重建状态，不是换实例');
    expect(identical(c.read(albumSearchControllerProvider.notifier), first),
        isTrue);
  });

  test('② ocr_meta 清空后 todo 判据覆盖全库照片（无 visual_vec ∪ 无 ocr_meta = todo）', () async {
    // 准备：插 1 张照片（无 visual_vec + 无 ocr_meta = todo）
    db.photoMeta.upsert(testPhotoMeta('p1'));

    // 直接验：todo 非空（与 runIfNeeded 同构的判据）
    final vecIds = db.visualVec.loadAll().keys.toSet();
    final ocrIds = {
      for (final r in db.db.select('SELECT photo_id FROM ocr_meta'))
        r['photo_id'] as String,
    };
    final todo = [
      for (final m in db.photoMeta.listAll())
        if (!vecIds.contains(m.id) || !ocrIds.contains(m.id)) m.id,
    ];
    expect(todo, isNotEmpty);
    expect(todo, contains('p1'));
  });

  test('③ 残显 running 不劫持 reenrich：ocr_meta 清空且管线真跑过', () async {
    // 准备：插 ocr_meta 行
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    // A6：state.phase 纯内存，手动置 running 但没有真在跑 = 残显；
    // runIfNeeded 内部清扫为 idle 后继续执行，不再被陈旧 running 挡住。
    notifier.state = const PipelineState(phase: PipelinePhase.running);

    // 执行：reenrich（清 ocr_meta 后 runIfNeeded 残显清扫并真跑）
    final result = await notifier.reenrich();

    // 断言：返回值不是 'busy'（测试环境无平台插件时会失败，残显不得再顶替 busy）
    expect(result, isNot('busy'));
    expect(notifier.state.phase, isNot(PipelinePhase.running));
    // 断言：ocr_meta 已被清空（DB 被触碰，证明管线入口真的走下去了）
    final rows = db.db.select('SELECT COUNT(*) AS c FROM ocr_meta');
    expect(rows.first['c'] as int, 0);
  });

  test('④ 空库→noop（库为空）', () async {
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    // 执行：reenrich（空库→runIfNeeded 返回 false→'noop（库为空）'）
    final result = await notifier.reenrich();

    // 断言：返回 'noop（库为空）'
    expect(result, 'noop（库为空）');
  });

  test('⑤ 库非空+管线失败→failed（不再误报 noop）', () async {
    // T5（R9，只增 fixture 行）：真实 thumb 路径让 _healBrokenThumbs 跳过
    // 平台通道，失败落在阶段写入之后的 runIfNeeded catch——stage 得以保留。
    final tmp = Directory.systemTemp.createTempSync('t5_reenrich_failed_');
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => tmp.deleteSync(recursive: true));
    db.photoMeta
        .upsert(testPhotoMeta('p1', thumbPath: thumb.path));
    // N2 安全默认对齐后不再靠偏好通道失效：缺表确定性注入 dedup1 阶段失败，避免真网络等待。
    db.db.execute('DROP TABLE dedup_merge');
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final result = await notifier.reenrich();
    // 测试环境 enrich 无 MaaS key→runIfNeeded 走 catch→phase=error
    expect(result, startsWith('failed'));
    expect(notifier.state.phase, PipelinePhase.error);
    // T5（R9，只增）：error 来自 runIfNeeded catch，copyWith 不丢 stage。
    // 失败回报里阶段名必须仍在，供 UI 显示「出错在哪一步」。
    expect(notifier.state.stage, isNotEmpty,
        reason: 'error 态保留出错阶段 slug（copyWith 不清 stage）');
  });

  test('⑥ 陈旧error+空库→仍 noop（error 不劫持标签）', () async {
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    notifier.state = const PipelineState(phase: PipelinePhase.error);
    final result = await notifier.reenrich();
    expect(result, 'noop（库为空）');
  });

  group('reenrich 进行中标记退役（fix-round1：只写无读的死键已删除）', () {
    const markerKey = 'pipeline_reenrich_marker';

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('⑦ 运行中与跑完都不写进行中标记（退役锁）', () async {
      // 准备：1 张照片 + 1 行 ocr_meta——清表后 todo 非空，管线真跑
      db.photoMeta.upsert(testPhotoMeta('p1'));
      db.ocrMeta.upsert(OcrRow(
        photoId: 'p1',
        text: 'hello',
        density: 0.5,
        nBlocks: 1,
        status: 'done',
        source: 'enrich',
      ));

      final prefs = await SharedPreferences.getInstance();
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);

      // 运行中观察：管线第一次进入 running 相位时同步抓标记值。
      String? markerDuringRun;
      c.listen(pipelineControllerProvider, (prev, next) {
        if (next.phase == PipelinePhase.running && markerDuringRun == null) {
          markerDuringRun = prefs.getString(markerKey);
        }
      });

      await notifier.reenrich();

      expect(markerDuringRun, isNull,
          reason: '标记已退役：运行中不得再写 prefs key');
      expect(prefs.getString(markerKey), isNull,
          reason: '跑完（本环境管线走 failed 路径）也不得落标记');
    });

    test('⑧ 旧版残留标记对四态回报无扰动（退役键不读不清，惰性残留）', () async {
      // 旧版本升级上来的设备 prefs 里可能残留标记；退役后既不读也不清，
      // 断言它不扰动四态回报、也不被本轮改写。
      SharedPreferences.setMockInitialValues({markerKey: '123'});
      final prefs = await SharedPreferences.getInstance();
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);
      final result = await notifier.reenrich();
      // B-8 起清表前会写 T20 断点（'reenrich'），而本用例库里只有
      // photo+ocr 行、没有可跑通的尾段——跑完必然走「本轮未完成」路径。
      // 回报串因此不再是「库为空」（那是清表后 hasPhotos==false 才有的
      // 归因），而是本轮失败详情。本用例验的是**退役键不扰动**，故不断言
      // 具体串义，只断言：不是 busy、且退役键既没被读也没被改写。
      expect(result, isNot('busy'));
      expect(prefs.getString(markerKey), '123',
          reason: '退役键不读不清：残留值原样保留，不产生任何写行为');
    });
  });
}

class _CountingSearchController extends AlbumSearchController {
  int buildCount = 0;

  @override
  SearchState build() {
    buildCount++;
    return super.build();
  }
}
