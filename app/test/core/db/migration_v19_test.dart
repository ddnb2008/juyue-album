/// schema v19 迁移测试（2026-09-26 dedup 污染清洗）。
///
/// 事故：stage1 旧阈值 dHash≤8 把扫描件误判同组 → 成员拷贝代表的
/// 向量/OCR/标签级联污染。v19 清洗：source='enrich_fc_copy' 的假 OCR
/// 行及其文本向量 + 全部 dedup 成员的拷贝向量/标签 + dedup_merge
/// 本体全清（新阈值下全量重算）；真 OCR 行与其向量保留。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig19');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  /// 播种污染形态：假 OCR（p_fake，source 标记）+ 真对照（p_real）+
  /// dedup 成员（p_member，向量/标签为拷贝污染）与代表（p_keep）。
  void seed(AppDatabase db) {
    db.db.execute(
        "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
        "VALUES ('p_fake', 'x', 0.1, 5, 'done', 'enrich_fc_copy', 0)");
    db.db.execute(
        "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
        "VALUES ('p_real', 'y', 0.1, 5, 'done', 'paddle', 0)");
    db.db.execute(
        "INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) "
        "VALUES ('b1', 'p_fake', x'00000000', 1, 0)");
    db.db.execute(
        "INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) "
        "VALUES ('b2', 'p_real', x'00000000', 1, 0)");
    db.db.execute(
        "INSERT INTO ocr_full_vec(photo_id, vec, created_at) "
        "VALUES ('p_fake', x'00000000', 0)");
    db.db.execute(
        "INSERT INTO dedup_merge(member_id, keep_id, stage, created_at) "
        "VALUES ('p_member', 'p_keep', 's1', 0)");
    db.db.execute(
        "INSERT INTO visual_vec(photo_id, vec, dim, model, created_at) "
        "VALUES ('p_member', x'00000000', 1, 'TongyiPlus', 0)");
    db.db.execute(
        "INSERT INTO visual_vec(photo_id, vec, dim, model, created_at) "
        "VALUES ('p_keep', x'00000000', 1, 'TongyiPlus', 0)");
    db.db.execute(
        "INSERT INTO photo_tag(photo_id, main_tag, created_at) "
        "VALUES ('p_member', 3, 0)");
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  int count(AppDatabase db, String table, [String where = '']) =>
      db.db.select('SELECT COUNT(*) c FROM $table $where').first['c'] as int;

  test('v18 库 → 升 v19：假 OCR 链清、dedup 成员向量/标签清、真行保留', () {
    final db = AppDatabase.openAt(dbFile);
    seed(db);
    db.db.execute('PRAGMA user_version = 18;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    // 假 OCR 行与其文本/全文向量被清。
    expect(count(db2, 'ocr_meta', "WHERE source='enrich_fc_copy'"), 0);
    expect(count(db2, 'text_block_vec3', "WHERE photo_id='p_fake'"), 0);
    expect(count(db2, 'ocr_full_vec'), 0);
    // 真 OCR 行保留（其文本向量行在 v19 保留；v21 换模清表后一并清，
    // 由 ocrvec 重嵌——本测试升级链已到 v21）。
    expect(count(db2, 'ocr_meta', "WHERE source='paddle'"), 1);
    expect(count(db2, 'text_block_vec3'), 0);
    // dedup 成员（含 keep 之外的 116 张口径）向量/标签清、代表向量保留。
    expect(count(db2, 'visual_vec', "WHERE photo_id='p_member'"), 0);
    expect(count(db2, 'visual_vec', "WHERE photo_id='p_keep'"), 1);
    expect(count(db2, 'photo_tag'), 0);
    // dedup_merge 全清（新阈值下全量重算）。
    expect(count(db2, 'dedup_merge'), 0);
    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('新库直接 v19；二次打开幂等（version 闸后不再触发删除）', () {
    final db = AppDatabase.openAt(dbFile);
    expect(
        db.db.select('PRAGMA user_version').first['user_version'], AppDatabase.schemaVersion);
    seed(db); // 已在 v19 的库再插入（不回拨版本）——重开不应误删。
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    expect(count(db2, 'ocr_meta'), 2);
    expect(count(db2, 'visual_vec'), 2);
    db2.close();
  });
}
