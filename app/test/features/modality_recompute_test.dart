// juyue_album/test/features/modality_recompute_test.dart
/// 全量 modality 重仲裁测试（2026-09-18）：存量回填 + 幂等。
/// 2026-09-23 架构契约 v18：recomputeModalityAll 重写为三字段纯事实
/// derive（取代旧级联仲裁），本组用例断言已对齐派生语义
/// （新语义正交判定锚定用例见 test/features/scan/modality_recompute_test.dart）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/modality_recompute.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('modre');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  void seed(String id, String modality,
      {double density = 0, int nBlocks = 0, int? tag, bool withOcr = true}) {
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, deleted, created_at) "
        "VALUES (?, 'p', 's', ?, 0, 0)",
        [id, modality]);
    if (withOcr) {
      db.db.execute(
          "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
          "VALUES (?, 'x', ?, ?, 'done', 'enrich_fc', 0)",
          [id, density, nBlocks]);
    }
    if (tag != null) {
      db.db.execute(
          "INSERT INTO photo_tag(photo_id, main_tag, created_at) VALUES (?, ?, 0)",
          [id, tag]);
    }
  }

  test('壁纸存量改判：density 过线但块数不足（p00514 实据）', () {
    seed('w', 'screenshot', density: 0.0534, nBlocks: 2, tag: 2);
    expect(recomputeModalityAll(db), 1);
    expect(db.photoMeta.findById('w')!.modality, MediaModality.photo);
  });

  test('真截图维持：density 过线且块数达标', () {
    seed('s', 'screenshot', density: 0.30, nBlocks: 31, tag: 0);
    // modality 维持 screenshot；改判 1 张 = text_dominant 粗回填 0→1
    // 首次 derive（契约 v18：新字段首次 derive 也算改判）。
    expect(recomputeModalityAll(db), 1);
    expect(db.photoMeta.findById('s')!.modality, MediaModality.screenshot);
    expect(db.photoMeta.findById('s')!.textDominant, isTrue);
  });

  test('拍屏改判：有 EXIF 但文字密集（tag 0）→ screenshot', () {
    seed('p', 'photo', density: 0.28, nBlocks: 125, tag: 0);
    expect(recomputeModalityAll(db), 1);
    expect(db.photoMeta.findById('p')!.modality, MediaModality.screenshot);
  });

  test('无 OCR 行 → 纯事实 derive（saved 非文字 → photo），二次运行幂等', () {
    // 契约 v18：derive 只读持久事实（目录/EXIF/OCR 表），无「信息不足
    // 维持启发式」分支——无 OCR 即 textDominant=false。
    seed('n', 'screenshot', withOcr: false);
    expect(recomputeModalityAll(db), 1);
    expect(db.photoMeta.findById('n')!.modality, MediaModality.photo);
    expect(recomputeModalityAll(db), 0);
  });
}