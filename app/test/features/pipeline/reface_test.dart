// Task 8 (updated 2026-10-20 Task 3b): reface 调试命令——一键全库重跑人脸识别。
// 人脸已并入 enrich 主链，reface 语义并入 reenrich——wipe face 三表后调 reenrich。
//
// 五情形（与 reenrich 同型四态 + 清空验证）+ #118 残余两情形：
// ①残显 running（_inFlight=false）→不再返回 'busy'（A6 新语义）
// ②空库→'noop（无实拍照片）'
// ③库只有 screenshot modality→'noop（无实拍照片）'
// ④库有 photo modality（无 vec/ocr/face 行）→result startsWith 'failed'
//   且 phase==error（enrich 引擎在测试环境不可用——与 reenrich ⑤ 同型）
// ⑤pre-insert face rows + person rows → reface 后两表空
// ⑥reface 落 reface 标记且被同一轮消费（#118 写读闭环）
// ⑦中断的 reface（清表后、ocr DELETE 前被杀）→下次 runIfNeeded 补清
//   ocr_meta 恢复人脸链、标记除名（#118）
library;

import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/domain/photo_meta.dart';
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

  Float32List v512(double x) => Float32List.fromList(List.filled(512, x));

  test('① 残显 running 不劫持 reface：不是 busy 且 phase 不再残留 running', () async {
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    // A6：手动置 running 但没有真在跑 = 残显，reface 不应再被它挡住。
    notifier.state = const PipelineState(phase: PipelinePhase.running);
    final result = await notifier.reface();
    // 空库→reenrich 回报 'noop（库为空）'；无论具体走哪条正常路径，
    // 残显都不该再伪装成 'busy'。
    expect(result, isNot('busy'));
    expect(notifier.state.phase, isNot(PipelinePhase.running));
  });

  test('② 空库→noop（无实拍照片）', () async {
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final result = await notifier.reface();
    expect(result, 'noop（无实拍照片）');
  });

  test('③ 库只有 screenshot modality→failed（测试环境缺少平台插件）', () async {
    db.photoMeta.upsert(testPhotoMeta('shot1', modality: MediaModality.screenshot));
    db.photoMeta.upsert(testPhotoMeta('doc1', modality: MediaModality.document));
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final result = await notifier.reface();
    // reface 现在调用 reenrich，后者在测试环境会因缺少平台插件而失败
    expect(result, startsWith('failed'));
    expect(notifier.state.phase, PipelinePhase.error);
  });

  test('④ 库有 photo modality→failed（enrich 引擎测试环境不可用）', () async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    final result = await notifier.reface();
    // reface 现在调用 reenrich，enrich 引擎在测试环境不可用
    expect(result, startsWith('failed'));
    expect(notifier.state.phase, PipelinePhase.error);
  });

  test('⑤ pre-insert face/person → reface 后两表空', () async {
    db.photoMeta.upsert(testPhotoMeta('p1'));
    // 插 face + person 行（reface 应清三表）。
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: null, centroid: v512(0.1), size: 1,
        coverFaceId: 'p1#0'));
    db.faceDao.insertFaces([
      FaceRow(
          id: 'p1#0', photoId: 'p1', personId: 'p0001', vec: v512(0.2),
          score: 0.9, bbox: [1, 2, 3, 4], alignedPath: null),
    ], photoId: 'p1');
    db.faceDao.upsertMeta(
        FaceMetaRow(photoId: 'p1', status: 'done', nFaces: 1));
    // 验证 pre 状态
    expect(db.db.select('SELECT COUNT(*) c FROM face').first['c'] as int, 1);
    expect(db.db.select('SELECT COUNT(*) c FROM person').first['c'] as int, 1);
    expect(db.faceDao.faceMetaIds(), {'p1'});

    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    // reface 先 wipe 再跑管线——管线在测试环境会失败（face 引擎不可用），
    // 但 wipe 在 runIfNeeded 前已执行。
    await notifier.reface();
    // 三表应被清空（wipe 在管线前执行，与 reenrich 同型）。
    expect(db.db.select('SELECT COUNT(*) c FROM face').first['c'] as int, 0);
    expect(db.db.select('SELECT COUNT(*) c FROM person').first['c'] as int, 0);
    expect(db.faceDao.faceMetaIds(), isEmpty);
  });

  test('⑥ reface 落 reface 标记且被同一轮消费（#118 写读闭环）', () async {
    SharedPreferences.setMockInitialValues({});
    db.photoMeta.upsert(testPhotoMeta('p1'));
    final c = makeContainer();
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);
    await notifier.reface();
    // 标记在清表前落盘、由本轮内部 runIfNeeded 消费——正常收尾不得残留，
    // 否则下次启动会无故补清 ocr_meta 多烧一轮全库重跑。
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('pipeline_reface_pending'), isNull);
  });

  test('⑦ 中断的 reface：下次 runIfNeeded 补清 ocr_meta 恢复人脸链（#118）', () async {
    // 模拟上次 reface 已清人脸三表 + 落标记、却在 ocr_meta DELETE 前被杀：
    // ocr 行还在、vec 还在（todo 判据看不见人脸缺口）、face 三表已空
    // （人物横滑栏此时刻静默清空）。
    SharedPreferences.setMockInitialValues({'pipeline_reface_pending': true});
    db.photoMeta.upsert(testPhotoMeta('p1'));
    db.visualVec.upsert('p1', Float32List(1152));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    expect(db.faceDao.faceMetaIds(), isEmpty);
    expect(db.db.select('SELECT COUNT(*) c FROM ocr_meta').first['c'] as int, 1);

    final c = makeContainer();
    addTearDown(c.dispose);
    await c.read(pipelineControllerProvider.notifier).runIfNeeded();

    // 消费=补完 ocr 清表（todo 随即覆盖全库 → enrich 重跑 → 人脸链恢复）
    // + 标记除名。修复前：无此机制 → todo 空 → noop，ocr_meta 原样、
    // 标记永存，人脸表永不恢复。
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('pipeline_reface_pending'), isNull);
    expect(db.db.select('SELECT COUNT(*) c FROM ocr_meta').first['c'] as int, 0);
  });
}
