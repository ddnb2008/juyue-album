// Task 4 red-first test: local-mode OCR lane (ppocr text + text-tower 768 vec).
//
// Three scenarios:
// 1. OCR success → ocr_meta + ocr_full_vec(768) written + visual lanes unchanged
// 2. OCR exception → partial contains 'ocr:' prefix + visual lanes still written
// 3. No OCR deps (backward compat) → behavior identical to current (no OCR writes)

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/ocr_full_vec_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/data/ocr/ocr_service.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import 'local_enrich_fixture.dart';

void main() {
  group('LocalEnrichRunner OCR lane', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;
    late OcrMetaDao ocrMetaDao;
    late OcrFullVecDao ocrFullVecDao;
    late FakeEggVisionEmbed fakeVisionEmbed;
    late _FakeOcrService fakeOcrService;
    late Future<Float32List> Function(String text) fakeTextEmbedFn;

    /// 带 OCR 班全依赖的 runner 构造（6 处重复的 9 行收敛点；
    /// 「No OCR deps」用例显式不走此闭包）。
    LocalEnrichRunner make() => LocalEnrichRunner(
          embedder: fakeVisionEmbed,
          photoTagDao: photoTagDao,
          visualVecStore: visualVecStore,
          ocrService: fakeOcrService,
          textEmbedFn: fakeTextEmbedFn,
          ocrMetaDao: ocrMetaDao,
          ocrFullVecDao: ocrFullVecDao,
        );

    setUp(() {
      fx = localEnrichFixture();
      photoTagDao = fx.photoTagDao;
      visualVecStore = fx.visualVecStore;
      ocrMetaDao = fx.ocrMetaDao;
      ocrFullVecDao = fx.ocrFullVecDao;
      fakeVisionEmbed = fx.embed;
      fakeOcrService = _FakeOcrService();
      fakeTextEmbedFn = (String text) async {
        // Fixed 768-dim vector
        return Float32List.fromList(
            List.generate(768, (i) => i < 10 ? (i + 1).toDouble() : 0.0));
      };
    });

    test('OCR success → ocr_meta + ocr_full_vec written, visual lanes unchanged',
        () async {
      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_001',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Visual lanes still written
      expect(result.partial, isEmpty);
      expect(result.visualVec, isNotNull);
      expect(result.visualVec!.length, 768);
      expect(result.mainTag, isNotNull);

      final tagRow = photoTagDao.get('test_ocr_001');
      expect(tagRow, isNotNull);

      final visVec = visualVecStore.get('test_ocr_001');
      expect(visVec, isNotNull);

      // OCR lanes written
      final ocrRow = ocrMetaDao.get('test_ocr_001');
      expect(ocrRow, isNotNull);
      expect(ocrRow!.text, '菜单 价格');
      expect(ocrRow.density, 0.05);
      expect(ocrRow.nBlocks, 2);
      expect(ocrRow.status, 'done');
      expect(ocrRow.source, 'paddle_native');

      final ocrVec = ocrFullVecDao.load('test_ocr_001');
      expect(ocrVec, isNotNull);
      expect(ocrVec!.length, 768);
    });

    test('OCR exception → partial contains ocr: prefix, visual lanes still written',
        () async {
      fakeOcrService.shouldFail = true;

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_002',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Visual lanes still written (not dragged down by OCR failure)
      expect(result.visualVec, isNotNull);
      expect(result.mainTag, isNotNull);

      final tagRow = photoTagDao.get('test_ocr_002');
      expect(tagRow, isNotNull);

      final visVec = visualVecStore.get('test_ocr_002');
      expect(visVec, isNotNull);

      // OCR partial
      expect(result.partial, contains('ocr:recog'));

      // No OCR writes
      final ocrRow = ocrMetaDao.get('test_ocr_002');
      expect(ocrRow, isNull);

      final ocrVec = ocrFullVecDao.load('test_ocr_002');
      expect(ocrVec, isNull);
    });

    test('No OCR deps (backward compat) → behavior identical to current',
        () async {
      final runner = LocalEnrichRunner(
        embedder: fakeVisionEmbed,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
        // No OCR deps passed
      );

      final result = await runner.enrichOne(
        photoId: 'test_ocr_003',
        imagePath: '/fake/image.jpg',
      );

      // Visual lanes written
      expect(result.partial, isEmpty);
      expect(result.visualVec, isNotNull);
      expect(result.mainTag, isNotNull);

      final tagRow = photoTagDao.get('test_ocr_003');
      expect(tagRow, isNotNull);

      final visVec = visualVecStore.get('test_ocr_003');
      expect(visVec, isNotNull);

      // No OCR writes
      final ocrRow = ocrMetaDao.get('test_ocr_003');
      expect(ocrRow, isNull);

      final ocrVec = ocrFullVecDao.load('test_ocr_003');
      expect(ocrVec, isNull);
    });

    test('OCR success with no text → ocr_meta written with empty text, no ocr_full_vec',
        () async {
      fakeOcrService.hasNoText = true;

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_004',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Visual lanes still written
      expect(result.partial, isEmpty);
      expect(result.visualVec, isNotNull);
      expect(result.mainTag, isNotNull);

      final tagRow = photoTagDao.get('test_ocr_004');
      expect(tagRow, isNotNull);

      final visVec = visualVecStore.get('test_ocr_004');
      expect(visVec, isNotNull);

      // OCR meta row written with empty text (饿死 done 判据修复)
      final ocrRow = ocrMetaDao.get('test_ocr_004');
      expect(ocrRow, isNotNull);
      expect(ocrRow!.text, isEmpty);
      expect(ocrRow.density, 0.0);
      expect(ocrRow.nBlocks, 0);
      expect(ocrRow.status, 'done');
      expect(ocrRow.source, 'paddle_native');

      // No OCR vector (空文本无向量)
      final ocrVec = ocrFullVecDao.load('test_ocr_004');
      expect(ocrVec, isNull);
    });

    test(
        'OCR status=failed (no throw, e.g. missing models) → no row, photo stays in todo',
        () async {
      fakeOcrService.returnFailed = true;

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_008',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Visual lanes still written (not dragged down by OCR failure)
      expect(result.visualVec, isNotNull);
      expect(result.mainTag, isNotNull);
      expect(photoTagDao.get('test_ocr_008'), isNotNull);
      expect(visualVecStore.get('test_ocr_008'), isNotNull);

      // failed → partial ocr:recog + no row write → ocr_meta 缺位=照片留 todo
      expect(result.partial, contains('ocr:recog'));
      expect(result.ocrText, isNull);
      expect(ocrMetaDao.get('test_ocr_008'), isNull);
      expect(ocrFullVecDao.load('test_ocr_008'), isNull);
    });

    test('visual_vec exists → embedder NOT called, OCR lane still runs',
        () async {
      // Pre-populate visual_vec
      final existingVec = Float32List.fromList(
          List.generate(768, (i) => i < 8 ? (i + 1).toDouble() : 0.0));
      visualVecStore.upsert('test_ocr_005', existingVec);

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_005',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Vision skipped
      expect(result.visualVec, isNull); // No vec in result (skipped)
      expect(result.mainTag, isNull); // No mainTag (skipped)
      expect(result.rawTags, isEmpty); // No rawTags (skipped)

      // embedder.embed was NOT called (no additional calls)
      // The pre-existing vec is still there
      final visVec = visualVecStore.get('test_ocr_005');
      expect(visVec, isNotNull);
      expect(visVec!.length, 768);

      // photo_tag was NOT upserted (vision lane skipped)
      final tagRow = photoTagDao.get('test_ocr_005');
      expect(tagRow, isNull);

      // OCR lane still runs (ocr_meta missing)
      final ocrRow = ocrMetaDao.get('test_ocr_005');
      expect(ocrRow, isNotNull);
      expect(ocrRow!.text, '菜单 价格');

      final ocrVec = ocrFullVecDao.load('test_ocr_005');
      expect(ocrVec, isNotNull);
      expect(ocrVec!.length, 768);
    });

    test('ocr_meta exists → OCR service NOT called, vision lane still runs',
        () async {
      // Pre-populate ocr_meta
      ocrMetaDao.upsert(OcrRow(
        photoId: 'test_ocr_006',
        text: 'existing text',
        density: 0.1,
        nBlocks: 3,
        status: 'done',
        source: 'paddle_native',
      ));

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_006',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Vision lane runs (visual_vec missing)
      expect(result.visualVec, isNotNull);
      expect(result.mainTag, isNotNull);
      expect(result.rawTags, isNotEmpty);

      final tagRow = photoTagDao.get('test_ocr_006');
      expect(tagRow, isNotNull);

      final visVec = visualVecStore.get('test_ocr_006');
      expect(visVec, isNotNull);

      // OCR skipped (ocr_meta exists)
      expect(result.ocrText, isNull);
      expect(result.ocrVec, isNull);

      // ocr_meta unchanged (not overwritten)
      final ocrRow = ocrMetaDao.get('test_ocr_006');
      expect(ocrRow, isNotNull);
      expect(ocrRow!.text, 'existing text'); // Original text preserved

      // No OCR vector written
      final ocrVec = ocrFullVecDao.load('test_ocr_006');
      expect(ocrVec, isNull);
    });

    test('both visual_vec and ocr_meta exist → neither lane runs, fast path',
        () async {
      // Pre-populate both
      final existingVec = Float32List.fromList(
          List.generate(768, (i) => i < 8 ? (i + 1).toDouble() : 0.0));
      visualVecStore.upsert('test_ocr_007', existingVec);
      ocrMetaDao.upsert(OcrRow(
        photoId: 'test_ocr_007',
        text: 'existing text',
        density: 0.1,
        nBlocks: 3,
        status: 'done',
        source: 'paddle_native',
      ));

      final runner = make();

      final result = await runner.enrichOne(
        photoId: 'test_ocr_007',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // Both lanes skipped
      expect(result.visualVec, isNull);
      expect(result.mainTag, isNull);
      expect(result.rawTags, isEmpty);
      expect(result.ocrText, isNull);
      expect(result.ocrVec, isNull);
      expect(result.partial, isEmpty);

      // DB unchanged
      final tagRow = photoTagDao.get('test_ocr_007');
      expect(tagRow, isNull);

      final visVec = visualVecStore.get('test_ocr_007');
      expect(visVec, isNotNull);
      expect(visVec!.length, 768);

      final ocrRow = ocrMetaDao.get('test_ocr_007');
      expect(ocrRow, isNotNull);
      expect(ocrRow!.text, 'existing text');
    });

    test('#141 textEmbed 抛错 → 不落 ocr_meta 行（无半提交），下轮可重试',
        () async {
      // 旧序（done 行先、textEmbed 后）会留下 done 行+缺向量=OCR 班永久
      // 跳过；新序向量先行，textEmbed 抛错时无任何行落库。
      fakeTextEmbedFn = (String text) async =>
          throw StateError('text embed failed');

      final runner = make();
      final result = await runner.enrichOne(
        photoId: 'test_ocr_011',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      expect(result.partial, contains('ocr:recog'));
      // 半提交铁证：ocr_meta/ocr_full_vec 零行（旧实现 ocr_meta 必有行）
      expect(ocrMetaDao.get('test_ocr_011'), isNull);
      expect(ocrFullVecDao.load('test_ocr_011'), isNull);
      // 视觉班不受累
      expect(visualVecStore.get('test_ocr_011'), isNotNull);
    });

    test('#219 status=failed 旧行 → OCR 班重试（不再被行存在永久禁用）',
        () async {
      ocrMetaDao.upsert(OcrRow(
        photoId: 'test_ocr_012',
        text: '',
        density: 0,
        nBlocks: 0,
        status: 'failed',
        source: 'paddle_native',
      ));

      final runner = make();
      final result = await runner.enrichOne(
        photoId: 'test_ocr_012',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // 非终态行触发重跑：recognize 被调用、成功后行被改写为 done
      expect(result.ocrText, '菜单 价格');
      final row = ocrMetaDao.get('test_ocr_012');
      expect(row, isNotNull);
      expect(row!.status, 'done');
      expect(row.text, '菜单 价格');
      expect(ocrFullVecDao.load('test_ocr_012'), isNotNull);
      expect(result.partial, isEmpty);
    });

    test('#219 status=imported 旧行仍视为终态跳过（对齐 donePhotoIds）',
        () async {
      fakeOcrService.shouldFail = true; // 若被重跑会抛错暴露
      ocrMetaDao.upsert(OcrRow(
        photoId: 'test_ocr_013',
        text: 'imported text',
        density: 0.1,
        nBlocks: 1,
        status: 'imported',
        source: 'import',
      ));

      final runner = make();
      final result = await runner.enrichOne(
        photoId: 'test_ocr_013',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      expect(result.partial, isEmpty);
      final row = ocrMetaDao.get('test_ocr_013');
      expect(row!.text, 'imported text'); // 原样保留
    });

    test('#289 width/height 未知 → OCR 班不跑不落（零面积伪终端禁绝）',
        () async {
      final runner = make();
      final result = await runner.enrichOne(
        photoId: 'test_ocr_014',
        imagePath: '/fake/image.jpg',
        // 宽高缺失（null）与显式 0 两个坏行形态
      );

      expect(result.partial, contains('ocr:recog'));
      expect(ocrMetaDao.get('test_ocr_014'), isNull);
      expect(ocrFullVecDao.load('test_ocr_014'), isNull);

      final result2 = await runner.enrichOne(
        photoId: 'test_ocr_015',
        imagePath: '/fake/image.jpg',
        width: 0,
        height: 0,
      );
      expect(result2.partial, contains('ocr:recog'));
      expect(ocrMetaDao.get('test_ocr_015'), isNull);
    });

    test('#218 异维残留 visual_vec → 视觉班重跑覆写（异维行不毒化 done 集）',
        () async {
      // 云 1152 维残留行（异构 DB/损坏行形态）：旧「行存在即跳」让它永久
      // 占位，topK 按维过滤=静默语料损失；新门按 768 维判，重跑覆写自愈。
      visualVecStore.upsert('test_ocr_016',
          Float32List.fromList(List.filled(1152, 0.5)));

      final runner = make();
      final result = await runner.enrichOne(
        photoId: 'test_ocr_016',
        imagePath: '/fake/image.jpg',
        width: 1920,
        height: 1080,
      );

      // 视觉班真跑了：mainTag/rawTags 在场，异维行被本地 768 向量覆写
      expect(result.mainTag, isNotNull);
      expect(result.rawTags, isNotEmpty);
      final visVec = visualVecStore.get('test_ocr_016');
      expect(visVec, isNotNull);
      expect(visVec!.length, 768);
      expect(photoTagDao.get('test_ocr_016'), isNotNull);
    });
  });
}

class _FakeOcrService implements OcrService {
  bool shouldFail = false;
  bool hasNoText = false;
  bool returnFailed = false;

  @override
  Future<OcrResult> recognize(File image,
      {required int width, required int height, int maxSideLen = 960}) async {
    if (shouldFail) {
      throw StateError('OCR failed');
    }
    if (returnFailed) {
      // PaddleOcrNativeService 实态：引擎失败返 failed 不抛异常
      //（paddle_ocr_native_service.dart catch-all）。
      return const OcrResult(
        text: '',
        density: 0,
        nBlocks: 0,
        status: 'failed',
        source: 'paddle_native',
      );
    }
    if (hasNoText) {
      return const OcrResult(
        text: '',
        density: 0.0,
        nBlocks: 0,
        status: 'done',
        source: 'paddle_native',
        meanScore: 0.0,
      );
    }
    return const OcrResult(
      text: '菜单 价格',
      density: 0.05,
      nBlocks: 2,
      status: 'done',
      source: 'paddle_native',
      meanScore: 0.9,
    );
  }

  @override
  void close() {}
}
