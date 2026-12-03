// juyue_album/test/features/enrich/local_done_ids_test.dart
/// 本地档三班 done 判据测试（2026-10-31 reface 假完成根因修）：
/// photo 完成=每个已装班都齐——visual_vec ∧ (OCR 班已装→ocr_meta) ∧
/// (人脸班已装→photo 域 face_meta)。班未装不计入要求（防永久重跑）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart'
    show localDoneIds;

PhotoMeta _p(
  String id, {
  MediaModality modality = MediaModality.photo,
}) =>
    PhotoMeta(
      id: id,
      path: 'p',
      sha256: 's',
      modality: modality,
    );

void main() {
  group('localDoneIds', () {
    test('all lanes installed: vec+ocr+face(photo) → done', () {
      final done = localDoneIds(
        metas: [_p('a')],
        vecIds: {'a'},
        ocrIds: {'a'},
        faceIds: {'a'},
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, {'a'});
    });

    test('all lanes installed: vec but NO ocr → NOT done (reface 假完成根因)', () {
      final done = localDoneIds(
        metas: [_p('a')],
        vecIds: {'a'},
        ocrIds: const {}, // OCR 班已装但 ocr_meta 缺行
        faceIds: {'a'},
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, isEmpty);
    });

    test('all lanes installed: vec+ocr but photo-domain NO face → NOT done', () {
      final done = localDoneIds(
        metas: [_p('a', modality: MediaModality.photo)],
        vecIds: {'a'},
        ocrIds: {'a'},
        faceIds: const {}, // 人脸班已装但 face_meta 缺行
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, isEmpty);
    });

    test('ocrInstalled=false: vec-only → done (no starvation)', () {
      final done = localDoneIds(
        metas: [_p('a')],
        vecIds: {'a'},
        ocrIds: const {}, // OCR 班未装→不要求 ocr_meta
        faceIds: {'a'},
        ocrInstalled: false,
        faceInstalled: true,
      );
      expect(done, {'a'});
    });

    test('faceInstalled=false: vec+ocr photo-domain NO face → done (no starvation)', () {
      final done = localDoneIds(
        metas: [_p('a', modality: MediaModality.photo)],
        vecIds: {'a'},
        ocrIds: {'a'},
        faceIds: const {}, // 人脸班未装→不要求 face_meta
        ocrInstalled: true,
        faceInstalled: false,
      );
      expect(done, {'a'});
    });

    test('screenshot/document: no face_meta required regardless of faceInstalled', () {
      final doneScreenshot = localDoneIds(
        metas: [_p('a', modality: MediaModality.screenshot)],
        vecIds: {'a'},
        ocrIds: {'a'},
        faceIds: const {}, // 人脸班已装但截图不需 face_meta
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(doneScreenshot, {'a'});

      final doneDocument = localDoneIds(
        metas: [_p('b', modality: MediaModality.document)],
        vecIds: {'b'},
        ocrIds: {'b'},
        faceIds: const {}, // 人脸班已装但文档不需 face_meta
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(doneDocument, {'b'});
    });

    test('mixed modalities: photo needs face, screenshot/document do not', () {
      final done = localDoneIds(
        metas: [
          _p('photo1', modality: MediaModality.photo),
          _p('screenshot1', modality: MediaModality.screenshot),
          _p('doc1', modality: MediaModality.document),
        ],
        vecIds: {'photo1', 'screenshot1', 'doc1'},
        ocrIds: {'photo1', 'screenshot1', 'doc1'},
        faceIds: {'photo1'}, // 只有 photo1 有 face_meta
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, {'photo1', 'screenshot1', 'doc1'});
    });

    test('empty metas → empty done', () {
      final done = localDoneIds(
        metas: const [],
        vecIds: {'a'},
        ocrIds: {'a'},
        faceIds: {'a'},
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, isEmpty);
    });

    test('vec missing → NOT done regardless of other lanes', () {
      final done = localDoneIds(
        metas: [_p('a')],
        vecIds: const {}, // visual_vec 缺行
        ocrIds: {'a'},
        faceIds: {'a'},
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, isEmpty);
    });

    test('OCR success with no text → still done (饿死 done 判据修复)', () {
      // 无文本照片（相机片 wx_camera 类）OCR 成功但无字：
      // ocr_meta 行存在（text=''）+ ocr_full_vec 无行 → done 判据满足
      final done = localDoneIds(
        metas: [_p('a')],
        vecIds: {'a'},
        ocrIds: {'a'}, // ocr_meta 有行
        faceIds: {'a'},
        ocrInstalled: true,
        faceInstalled: true,
      );
      expect(done, {'a'});
    });
  });
}
