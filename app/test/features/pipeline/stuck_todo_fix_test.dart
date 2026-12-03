/// T-STUCK-1 回归锁：「有 visual_vec + done ocr_meta + 无 face_meta」的 photo
/// 域照片不再永久卡在管线 todo 里。修前 _computeTodoIds 多一条 face 判据，
/// 导致 enrich 已 done 的照片仍被 todo 选中、管线永远到不了 noop。
///
/// 三条测试全部走公开 runIfNeeded()（_computeTodoIds 是私有方法）。
/// 断言 state 四元（phase/stage/pending/error），其中 pending = todoBefore.length
/// 是「此行在不在 todo 里」的直接镜像，不借道任何下游失败。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart'
    show EnrichController, enrichControllerProvider;
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, thumbsDirProvider;

import '../../helpers/db_kit.dart';

void _vec(AppDatabase db, String id) {
  db.visualVec.upsert(id, Float32List(512)..fillRange(0, 512, 0.1));
}

void _ocrDone(AppDatabase db, String id) {
  db.ocrMeta.upsert(OcrRow(
    photoId: id,
    text: '',
    density: 0,
    nBlocks: 0,
    status: 'done',
    source: 'test',
  ));
}

void _ocrFailed(AppDatabase db, String id) {
  db.ocrMeta.upsert(OcrRow(
    photoId: id,
    text: '',
    density: 0,
    nBlocks: 0,
    status: 'failed',
    source: 'test',
  ));
}

void _face(AppDatabase db, String id) {
  db.db.execute(
      'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', [id, 0]);
}

/// 写一个假 JPEG 头文件作为 thumbPath，避免 _healBrokenThumbs 触发平台调用。
String _makeThumbFile(Directory dir, String id) {
  final f = File('${dir.path}/thumb_$id.jpg');
  f.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]); // Fake JPEG header
  return f.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory thumbsDir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = tempDb();
    thumbsDir = Directory.systemTemp.createTempSync('stuck_thumbs');
    addTearDown(() {
      if (thumbsDir.existsSync()) thumbsDir.deleteSync(recursive: true);
    });
  });

  /// U16（2026-11-14）flaky 稳定化：enrich 换「停车场」假件——start() 内
  /// 永不完成，管线停在 enrich 阶段门口，真 enrich 泳道（health 预热→todo
  /// 查询→publishProgress 逐事件查 donePhotoIds）不再与测试结束/DB 关闭
  /// 赛跑。此前 T4 靠定长 100ms 睡眠碰巧让 sweep 启动期查询落进测试窗口
  /// （满载并发下超窗=「failed after completed」假红，B1 实录），T2 同款
  /// 潜在竞态。停车场假件让该窗口恒为零，断言与判据一字不改（todo 判据
  /// 在 enrich.start 之前算定，enrich 行为与本文件全部断言无涉）。
  ProviderContainer makeContainer() => ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
        thumbsDirProvider.overrideWith((ref) async => thumbsDir),
        enrichControllerProvider.overrideWith(() => _ParkedEnrich()),
      ]);

  test('T1：vec+done ocr+无 face 的 photo 域 → todo 为空（修前红）', () async {
    // 关键回归锁：修前 _computeTodoIds 因 face 判据把此行算进 todo，
    // pending = 1；修后 todo 为空，pending = 0。
    db.photoMeta.upsert(testPhotoMeta(
      'p_stuck',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_stuck'),
    ));
    _vec(db, 'p_stuck');
    _ocrDone(db, 'p_stuck');
    // 故意不插 face_meta

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.runIfNeeded();
    final s = notifier.state;

    expect(s.pending, 0,
        reason: 'vec+done ocr 齐 = enrich 已 done；无 face_meta 不应再卡 todo');
    expect(s.phase, PipelinePhase.idle,
        reason: 'todo 为空 → 直接构造 idle 重置');
    expect(s.stage, '',
        reason: 'idle 重置 stage 为空');
    expect(s.error, isNull,
        reason: 'noop 路径无错误');
  });

  test('T2：T1 同行 + 另一张真待处理 → runIfNeeded 启动管线（不过度修）', () async {
    db.photoMeta.upsert(testPhotoMeta(
      'p_done',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_done'),
    ));
    _vec(db, 'p_done');
    _ocrDone(db, 'p_done');

    db.photoMeta.upsert(testPhotoMeta(
      'p_todo',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_todo'),
    ));
    // p_todo：无 vec、无 ocr → 真待处理

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    // Start the pipeline but don't wait for completion (it will hang in test env)
    final future = notifier.runIfNeeded();

    // 轮询等管线到达 running（2026-11-10 修 flaky）：原来是定长 100ms 睡眠，
    // 与 agent 套件合跑时（跑完 342 条的机器负载）启动没走完就断言，
    // 1/3 概率假红。判据改成「state 离开 idle」——启动前的 await 链
    // （读设置/算 todo）在慢机上可以轻松超 100ms。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (notifier.state.phase == PipelinePhase.idle &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    // Check that the pipeline detected work to do
    // pending should be 1 (only p_todo, not p_done which has vec+ocr)
    expect(notifier.state.pending, greaterThan(0),
        reason: 'p_todo 无 vec/ocr，todo 非空应启动管线（证明没有过度修）');

    // Cancel the hanging future
    future.timeout(const Duration(milliseconds: 1), onTimeout: () => false);
  });

  test('T3：三标记齐全（含 face_meta）→ todo 为空（旧路径没坏）', () async {
    db.photoMeta.upsert(testPhotoMeta(
      'p_full',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_full'),
    ));
    _vec(db, 'p_full');
    _ocrDone(db, 'p_full');
    _face(db, 'p_full');

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.runIfNeeded();
    final s = notifier.state;

    expect(s.pending, 0,
        reason: '三标记齐全 = 旧路径本就 noop，修后不变');
    expect(s.phase, PipelinePhase.idle,
        reason: 'idle 重置');
    expect(s.stage, '',
        reason: 'idle 重置 stage 为空');
  });

  test('T4：vec+failed ocr 行 → 仍入 todo（修前红）', () async {
    // 回归锁：修前 _computeTodoIds 用「存在 ocr_meta 行」当完成口径，
    // failed 行也算完成 → todo 永空 → runIfNeeded 永远 noop，OCR 失败
    // 一次的照片永久饿死。修后走 donePhotoIds()（failed 不是完成行）。
    db.photoMeta.upsert(testPhotoMeta(
      'p_ocrfail',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_ocrfail'),
    ));
    _vec(db, 'p_ocrfail');
    _ocrFailed(db, 'p_ocrfail');

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    // 不 await 全链（管线在测试环境会卡住，T2 同款）：等启动写 pending
    // 后断言。修前此行被当完成 → todo 空 → 立即 noop（pending=0）→ 红。
    // U16（2026-11-14）flaky 稳定化：原为定长 100ms 睡眠——满载并发下
    // 启动 await 链（读设置/算 todo）超 100ms，断言跑在 pending 写点前
    // → 假红。改 poll（T2 2026-11-10 同款机制）：判据=「pending>0」
    // （断言判据本身），修前 todo 空 → pending 恒 0 → 超时后断言照红，
    // 回归锁力度不变。断言一字不改。
    final future = notifier.runIfNeeded();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (notifier.state.pending == 0 &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(notifier.state.pending, greaterThan(0),
        reason: 'failed OCR 行不是完成行，照片必须留在 todo（不走 noop 早退）');

    // 悬挂 future 处置（T2 同款丢弃）：管线已停在 _ParkedEnrich 门口，
    // 永无后续事件，无 DB 竞态可泄漏。
    future.timeout(const Duration(milliseconds: 1), onTimeout: () => false);
  });

  test('T5：vec+done ocr 行 → 不入 todo（判据有区分度，非恒 true）', () async {
    // T4 的镜像：同样有 vec+ocr 行，仅 status 不同——done 必须仍算完成，
    // 证明修后判据区分 status 而非一律重跑。
    db.photoMeta.upsert(testPhotoMeta(
      'p_ocrdone',
      modality: MediaModality.photo,
      thumbPath: _makeThumbFile(thumbsDir, 'p_ocrdone'),
    ));
    _vec(db, 'p_ocrdone');
    _ocrDone(db, 'p_ocrdone');

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.runIfNeeded();
    final s = notifier.state;

    expect(s.pending, 0,
        reason: 'done 行=完成行，修后口径不变（与 T1 同判）');
    expect(s.phase, PipelinePhase.idle,
        reason: 'todo 为空 → noop');
  });
}

/// enrich「停车场」假件：start() 永不完成（管线停在 enrich 门口，无任何
/// 后台 DB 活动泄漏到测试结束之后）。todo 判据在 enrich.start 之前算定，
/// 本文件全部断言与之无涉（U16 2026-11-14）。
class _ParkedEnrich extends EnrichController {
  @override
  Future<List<String>> start({int? limit, void Function()? onBatchDone}) {
    return Completer<List<String>>().future;
  }
}
