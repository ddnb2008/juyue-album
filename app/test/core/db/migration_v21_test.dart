/// schema v21 迁移测试（2026-09-27 文本向量换模 flash→标准版）。
///
/// 旧 flash 空间的两张文本向量表（ocr_full_vec + text_block_vec3）全清，
/// 管线幂等重 derive（块由 ocrvec 补、全文由 backfillOcrFullVecs 补）；
/// 视觉空间（visual_vec，tongyi）与 OCR 文本（ocr_meta）不受影响。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig21');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  void seed(AppDatabase db) {
    db.db.execute(
        "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
        "VALUES ('p1', '旧 flash 空间全文', 0.1, 5, 'done', 'paddle', 0)");
    db.db.execute(
        "INSERT INTO ocr_full_vec(photo_id, vec, created_at) "
        "VALUES ('p1', x'00000000', 0)");
    db.db.execute(
        "INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) "
        "VALUES ('b1', 'p1', x'00000000', 1, 0)");
    db.db.execute(
        "INSERT INTO visual_vec(photo_id, vec, dim, model, created_at) "
        "VALUES ('p1', x'00000000', 1, 'TongyiPlus', 0)");
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  int count(AppDatabase db, String table, [String where = '']) =>
      db.db.select('SELECT COUNT(*) c FROM $table $where').first['c'] as int;

  test('v20 库 → 升 v21：两张文本向量表清空、ocr_meta/visual_vec 保留', () {
    final db = AppDatabase.openAt(dbFile);
    seed(db);
    db.db.execute('PRAGMA user_version = 20;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    expect(count(db2, 'ocr_full_vec'), 0);
    expect(count(db2, 'text_block_vec3'), 0);
    // OCR 文本与视觉向量保留（非文本空间）。
    expect(count(db2, 'ocr_meta'), 1);
    expect(count(db2, 'visual_vec'), 1);
    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('新库直接 v21；重插后再开不误删（version 闸后幂等）', () {
    final db = AppDatabase.openAt(dbFile);
    expect(db.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    seed(db); // 已在 v21 的库插入——重开不应清。
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    expect(count(db2, 'ocr_full_vec'), 1);
    expect(count(db2, 'text_block_vec3'), 1);
    db2.close();
  });
}
