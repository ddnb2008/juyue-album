/// schema v24 迁移测试（2026-10-09 回收站地基：deleted_at 列 + 墓碑 deleted=2 + 30天 purge）。
///
/// 老库（v23）含一条 `deleted=1, deleted_at=NULL` 行，openAt 升级后：
/// 1. PRAGMA table_info 含 deleted_at 列；
/// 2. 该行 deleted_at 非空（回填生效，从升级日起算 30 天）；
/// 3. 二次 openAt 幂等（列不重复加、回填不二次改——deleted_at IS NULL 守卫）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig24');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  void seedV23(AppDatabase db) {
    // 插入一条活行 + 一条软删行（deleted_at 列不存在于 v23，靠迁移补）
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) "
        "VALUES ('p1', '/p1.jpg', 's-p1', 'photo', 'exif', 100, 100, 0, 0)");
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) "
        "VALUES ('p2', '/p2.jpg', 's-p2', 'photo', 'exif', 100, 100, 1, 0)");
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  test('v23 老库 → 升 v24：deleted_at 列存在 + 软删行回填时间戳', () {
    final db = AppDatabase.openAt(dbFile);
    seedV23(db);
    db.db.execute('PRAGMA user_version = 23;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    // 列存在
    final cols = db2.db
        .select('PRAGMA table_info(photo_meta)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols, contains('deleted_at'));

    // 软删行回填生效（deleted_at 非空）
    final row = db2.db
        .select("SELECT deleted_at FROM photo_meta WHERE id = 'p2'")
        .first;
    expect(row['deleted_at'], isNotNull);
    expect(row['deleted_at'], isA<int>());

    // 活行 deleted_at 仍为 NULL
    final live = db2.db
        .select("SELECT deleted_at FROM photo_meta WHERE id = 'p1'")
        .first;
    expect(live['deleted_at'], isNull);

    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('二次 openAt 幂等：列不重复加、回填不二次改', () {
    final db = AppDatabase.openAt(dbFile);
    seedV23(db);
    db.db.execute('PRAGMA user_version = 23;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    final firstDeletedAt = db2.db
        .select("SELECT deleted_at FROM photo_meta WHERE id = 'p2'")
        .first['deleted_at'] as int;
    db2.close();

    final db3 = AppDatabase.openAt(dbFile);
    final secondDeletedAt = db3.db
        .select("SELECT deleted_at FROM photo_meta WHERE id = 'p2'")
        .first['deleted_at'] as int;
    // 回填不二次改（IS NULL 守卫）
    expect(secondDeletedAt, firstDeletedAt);
    db3.close();
  });
}
