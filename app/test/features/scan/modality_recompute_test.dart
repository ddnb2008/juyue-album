/// recompute derive 测试（架构契约 v18：输入全是持久事实，天然幂等）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/modality_recompute.dart';

void main() {
  late File dbFile;
  late AppDatabase db;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('recompute_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('拍的文档（Camera+EXIF+密度过线）→ document + camera + textDominant', () {
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: '/p.jpg',
      sha256: 'x',
      dirName: 'Camera',
      fileName: 'IMG_1.jpg',
      modality: MediaModality.screenshot, // 旧值（密度短路产物）
      mediaSource: MediaSource.saved, // 粗回填/默认值，首轮流被精修
      textDominant: false,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 15),
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: '文档内容',
      density: 0.30,
      nBlocks: 20,
      status: 'done',
      source: 'mlkit',
    ));
    final changed = recomputeModalityAll(db);
    expect(changed, 1);
    final m = db.photoMeta.findById('p1')!;
    expect(m.mediaSource, MediaSource.camera);
    expect(m.textDominant, isTrue);
    expect(m.modality, MediaModality.document); // A 病例 254/393/299 语义
  });

  test('带字的真照片（Camera+EXIF+密度过线但文字是背景）→ textDominant=true', () {
    // 契约派生规则：camera+textDominant → document。带招牌街景的
    // 照片会被判 document（展示层）——已知边界：大类终审由锚纠正回
    // 风景建筑；时间线参与（有真实时间）符合契约。断言锁定契约行为。
    db.photoMeta.upsert(PhotoMeta(
      id: 'p2',
      path: '/q.jpg',
      sha256: 'y',
      dirName: 'Camera',
      fileName: 'IMG_2.jpg',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 7, 20),
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p2',
      text: '招牌文字',
      density: 0.18,
      nBlocks: 9,
      status: 'done',
      source: 'mlkit',
    ));
    recomputeModalityAll(db);
    final m = db.photoMeta.findById('p2')!;
    expect(m.textDominant, isTrue);
    expect(m.modality, MediaModality.document);
  });

  test('二次运行幂等（纯事实输入）', () {
    db.photoMeta.upsert(PhotoMeta(
      id: 'p3',
      path: '/r.png',
      sha256: 'z',
      dirName: 'Screenshots',
      fileName: 'Screenshot_1.png',
      modality: MediaModality.screenshot,
    ));
    recomputeModalityAll(db);
    final first = recomputeModalityAll(db);
    expect(first, 0); // 第二轮零改判
  });
}
