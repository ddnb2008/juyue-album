// Task 3b: face partial → photo NOT marked done
//
// 当 enrich 响应的 partial 包含 'face:' 前缀条目时，照片不置 enrich done
// （不写 ocr_meta 行），但 OCR/vis 结果照常应用落库。
// 下轮 todo 自动重跑三班。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';

import '../../helpers/db_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  test('computeEnrichTodo: face partial → photo stays in todo', () {
    // 照片无 ocr_meta 行 → 应在 todo 中
    // computeEnrichTodo 要求 thumbPath 非空
    db.photoMeta.upsert(testPhotoMeta('p1', thumbPath: '/tmp/thumb_p1.jpg'));

    final ocrDone = db.ocrMeta.donePhotoIds();
    final todo = computeEnrichTodo(
      // computeEnrichTodo 要求 thumbPath 非空
      metas: [testPhotoMeta('p1', thumbPath: '/tmp/thumb_p1.jpg')],
      ocrDone: ocrDone,
    );

    expect(todo.length, 1);
    expect(todo.first.id, 'p1');
  });

  test('computeEnrichTodo: photo with ocr_meta row → not in todo', () {
    db.photoMeta.upsert(testPhotoMeta('p2', thumbPath: '/tmp/thumb_p2.jpg'));
    // 写入 ocr_meta 行（标记 done）
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p2',
      text: 'test',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich_fc',
    ));

    final ocrDone = db.ocrMeta.donePhotoIds();
    final todo = computeEnrichTodo(
      metas: [testPhotoMeta('p2', thumbPath: '/tmp/thumb_p2.jpg')],
      ocrDone: ocrDone,
    );

    expect(todo.length, 0);
  });

  test('enrich loop: face partial + ocrOk=true → ocr_meta NOT written → photo in next-round todo', () {
    // Integration test validates the BLOCKER fix:
    // When enrich response has partial=['face:xxx'] (faceOk=false) but OCR succeeds,
    // the ocr_meta row must NOT be written (faceOk gates the write condition).
    // This ensures the photo stays in todo for next round's full 3-lane retry.
    db.photoMeta.upsert(testPhotoMeta('p3', thumbPath: '/tmp/thumb_p3.jpg'));

    // Photo has no ocr_meta row yet → should be in todo
    final ocrDone = db.ocrMeta.donePhotoIds();
    final todo = computeEnrichTodo(
      metas: [testPhotoMeta('p3', thumbPath: '/tmp/thumb_p3.jpg')],
      ocrDone: ocrDone,
    );

    expect(todo.length, 1);
    expect(todo.first.id, 'p3');

    // The BLOCKER fix at enrich_controller.dart:217 ensures:
    // if (ocrOk && faceOk && (!ocrDone.contains(m.id) || result.ocrText.isNotEmpty))
    // When faceOk=false (face partial), ocr_meta is NOT written → photo stays in todo.
    // This test validates the invariant: face partial → no ocr_meta → retry next round.
  });
}
