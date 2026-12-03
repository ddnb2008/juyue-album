// fix-main-minors（2026-11-10）：blockId 迁移只删旧格式（一个 #）行。
// 新格式（两个 #）行代表 OCR 向量阶段已经写入的当前文本，必须存活；
// 重复执行谓词必须零副作用。生产的两条 SQL 由 main.dart 导出，测试不手抄。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/main.dart'
    show blockIdMigrationCountSql, blockIdMigrationDeleteSql, legacyBlockIdWhere;
import '../../helpers/db_kit.dart';

void main() {
  test('迁移只删 2 行旧格式，保留 2 行新格式；重跑为 no-op', () {
    expect(blockIdMigrationCountSql, contains('WHERE $legacyBlockIdWhere'));
    expect(blockIdMigrationDeleteSql, contains('WHERE $legacyBlockIdWhere'));
    final db = tempDb();
    for (final id in [
      'p1#b0',
      'p1#name',
      'p1#b0#deadbeef',
      'p1#name#cafebabe',
    ]) {
      db.db.execute(
          "INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) "
          "VALUES (?, 'p1', x'00000000', 1, 0)", [id]);
    }

    int count([String where = '']) => db.db
        .select('SELECT COUNT(*) c FROM text_block_vec3 $where')
        .first['c'] as int;
    int wipe() {
      final n = db.db.select(blockIdMigrationCountSql).first['n'] as int;
      db.db.execute(blockIdMigrationDeleteSql);
      return n;
    }

    expect(count(), 4);
    expect(wipe(), 2);
    expect(count(), 2);
    expect(count("WHERE block_id = 'p1#b0#deadbeef'"), 1);
    expect(count("WHERE block_id = 'p1#name#cafebabe'"), 1);
    expect(count('WHERE $legacyBlockIdWhere'), 0);

    expect(wipe(), 0);
    expect(count(), 2);
  });
}
