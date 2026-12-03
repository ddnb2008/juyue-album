/// T1（批 A P0-1）：runIfNeeded 终态清扫 / 策略门顺序 / 首灌计数豁免。
///
/// 只增测试：纯函数矩阵、空库首跑不消耗版本门、noop 重置治愈（可达的
/// 非 running 残显）、源序回归锁、满库零 todo 不再触发下一轮重聚、
/// 真在跑保护。测试环境 ActiveModePrefs.current() 的 debugPrint 噪声属预期。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/classify/recluster_policy.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;

import '../../helpers/db_kit.dart';

/// 把一张活照片标成管线 todo 完成（visual_vec ∪ ocr_meta ∪ face_meta 齐）。
void _complete(AppDatabase db, String id) {
  db.visualVec.upsert(id, Float32List(512)..fillRange(0, 512, 0.1));
  db.ocrMeta.upsert(OcrRow(
    photoId: id,
    text: '',
    density: 0,
    nBlocks: 0,
    status: 'done',
    source: 'test',
  ));
  db.db.execute(
      'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', [id, 0]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = tempDb();
  });

  ProviderContainer makeContainer() => ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);

  group('reclusterDriftDelta 三参纯函数', () {
    test('首灌排干豁免 (5,0,true)→0', () {
      expect(
          reclusterDriftDelta(
              todoBefore: 5, todoAfter: 0, firstIngest: true),
          0);
    });

    test('普通增量排干照常计数 (5,0,false)→5', () {
      expect(
          reclusterDriftDelta(
              todoBefore: 5, todoAfter: 0, firstIngest: false),
          5);
    });

    test('首灌未排干只计完成增量 (5,2,true)→3', () {
      expect(
          reclusterDriftDelta(
              todoBefore: 5, todoAfter: 2, firstIngest: true),
          3);
    });

    test('零 todo 两种 firstIngest 均为 0', () {
      for (final firstIngest in [true, false]) {
        expect(
            reclusterDriftDelta(
                todoBefore: 0, todoAfter: 0, firstIngest: firstIngest),
            0,
            reason: 'firstIngest=$firstIngest');
      }
    });

    test('运行中又入库导致负 delta，两种 firstIngest 均钳 0', () {
      for (final firstIngest in [true, false]) {
        expect(
            reclusterDriftDelta(
                todoBefore: 5, todoAfter: 8, firstIngest: firstIngest),
            0,
            reason: 'firstIngest=$firstIngest');
      }
    });
  });

  group('空库首帧 noop', () {
    test('空 DB 首跑不消耗版本门、不推计数、state 保持 idle', () async {
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);

      final ran = await notifier.runIfNeeded();

      expect(ran, isFalse);
      expect(await ReclusterPolicy.getVersion(), 0,
          reason: '空库不得消耗 v=0<2 版本门');
      expect(await ReclusterPolicy.getPhotoCount(), 0);
      expect(notifier.state.phase, PipelinePhase.idle);
      expect(notifier.state.stage, '');
    });

    test('noop 直接构造重置治愈非 running 残显（phase/stage/startedAt/error）',
        () async {
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);
      notifier.state = const PipelineState(
        phase: PipelinePhase.done,
        stage: 'recluster',
        pending: 7,
        error: '陈旧错误',
        startedAt: 123,
      );

      final ran = await notifier.runIfNeeded();

      expect(ran, isFalse);
      expect(notifier.state.phase, isNot(PipelinePhase.running));
      expect(notifier.state.stage, '');
      expect(notifier.state.startedAt, isNull,
          reason: '直接构造（非 copyWith）才清得掉 startedAt');
      expect(notifier.state.error, isNull);
      expect(notifier.state.pending, 0);
    });

    test('残显清扫：preset running 但 _inFlight=false + todo=0 → 清为 idle 且返回 false',
        () async {
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);
      notifier.state = const PipelineState(
        phase: PipelinePhase.running,
        stage: 'recluster',
        startedAt: 456,
      );

      final ran = await notifier.runIfNeeded();

      expect(ran, isFalse);
      expect(notifier.state.phase, PipelinePhase.idle);
      expect(notifier.state.stage, '');
      expect(notifier.state.startedAt, isNull,
          reason: '直接构造（非 copyWith）才清得掉 startedAt');
      expect(notifier.state.error, isNull);
      expect(notifier.state.pending, 0);
    });

    test('满库全 done（todo=0）：策略门不可达，下一轮空 todo 不重聚', () async {
      for (var i = 0; i < 3; i++) {
        final id = 'p$i';
        db.photoMeta.upsert(testPhotoMeta(id));
        _complete(db, id);
      }
      final c = makeContainer();
      addTearDown(c.dispose);
      final notifier = c.read(pipelineControllerProvider.notifier);

      final ran = await notifier.runIfNeeded();

      expect(ran, isFalse);
      expect(await ReclusterPolicy.getVersion(), 0,
          reason: '空判在策略门之前，版本门不消耗');
      expect(await ReclusterPolicy.getPhotoCount(), 0,
          reason: '与 recluster_counter_test ④ 互补：零完成不推计数');
      expect(notifier.state.phase, isNot(PipelinePhase.running));
      expect(notifier.state.stage, '');
    });
  });

  group('源序回归锁（R8，补充性防回挪）', () {
    test('剥注释后三段顺序 + 空判与策略门之间无 running 写点', () {
      final f = File('lib/features/pipeline/pipeline_controller.dart');
      // 本文件无块注释、无字符串字面量内 //；只剔 /// 与 // 注释行及行尾注释。
      final body = f
          .readAsStringSync()
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('//'))
          .map((line) => line.replaceFirst(RegExp(r'\s*//.*$'), ''))
          .join('\n');

      // #230（2026-11-13）：todoBefore 提升到飞行检查 try 外（异常兜错误
      // 终端），声明形态由 `final todoBefore = …` 变为 try 内赋值；锚随
      // 形态更新，锁的顺序语义不变（赋值仍须先于空判与策略门）。
      final decl = body.indexOf('todoBefore = _computeTodoIds(db)');
      // Q0 B2r3：空判加流会话放行例外（`&& !streamDedupDue`），锚放宽到
      // `if (todoBefore.isEmpty` 前缀——顺序语义（空判在声明后、策略门前）
      // 不变，仅条件多了不触发的流会话例外。
      final empty = body.indexOf('if (todoBefore.isEmpty');
      // B3-T8：指纹缺席条件与原 OR 门合并（老库必须无条件写实一次），
      // 锚改成合并门首行；空判之前不得写 running 的顺序语义不变。
      final gate = body.indexOf(
          'if (fingerprintAbsent || await ReclusterPolicy.shouldRecluster())',
          empty);
      // 「本轮开工」的 running 写点：以 running 相位为锚，而不是以
      // `PipelineState(` 为锚——B-3 起空判分支内合法地存在一个 error 相位
      // 写点（自动重试已暂停），按类名找会先命中它。
      final runningRunStart =
          body.indexOf('phase: PipelinePhase.running', empty);
      final policyRunning =
          body.indexOf('phase: PipelinePhase.running', empty);
      expect(policyRunning, greaterThanOrEqualTo(0));

      expect(decl, greaterThanOrEqualTo(0), reason: 'todoBefore 声明须存在');
      expect(empty, greaterThan(decl), reason: '空判须在声明之后');
      expect(gate, greaterThan(empty), reason: '策略门须在空判之后');
      expect(body.substring(empty, gate),
          isNot(contains('phase: PipelinePhase.running')),
          reason: '空判与策略门调用之间不得写 running');
      expect(policyRunning, greaterThan(gate),
          reason: '策略门内 running 写点须在门调用之后');
      expect(runningRunStart, greaterThanOrEqualTo(gate),
          reason: '本轮开工的 running 写点须在策略门之后');
    });
  });
}
