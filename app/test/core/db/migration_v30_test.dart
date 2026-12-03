/// schema v30 迁移测试（2026-10-27 视频时长：duration_ms 列）。
///
/// 老库（v29）升级后：
/// 1. PRAGMA table_info 含 duration_ms 列（nullable INTEGER）；
/// 2. 旧行 duration_ms 为 NULL（迁移只加列不动数据）；
/// 3. 二次 openAt 幂等（列不重复加）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig30');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  void seedV29(AppDatabase db) {
    // 插入一条照片行 + 一条视频行（duration_ms 列不存在于 v29）
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at, kind) "
        "VALUES ('p1', '/p1.jpg', 's-p1', 'photo', 'exif', 100, 100, 0, 0, 'image')");
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at, kind) "
        "VALUES ('v1', '/v1.mp4', 's-v1', 'photo', 'exif', 100, 100, 0, 0, 'video')");
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  test('v29 老库 → 升 v30：duration_ms 列存在 + 旧行不受影响', () {
    final db = AppDatabase.openAt(dbFile);
    seedV29(db);
    db.db.execute('PRAGMA user_version = 29;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    // 列存在
    final cols = db2.db
        .select('PRAGMA table_info(photo_meta)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols, contains('duration_ms'));

    // 照片行 duration_ms 为 NULL
    final photo = db2.db
        .select("SELECT duration_ms FROM photo_meta WHERE id = 'p1'")
        .first;
    expect(photo['duration_ms'], isNull);

    // 视频行 duration_ms 为 NULL（迁移不填值）
    final video = db2.db
        .select("SELECT duration_ms FROM photo_meta WHERE id = 'v1'")
        .first;
    expect(video['duration_ms'], isNull);

    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('二次 openAt 幂等：列不重复加', () {
    final db = AppDatabase.openAt(dbFile);
    seedV29(db);
    db.db.execute('PRAGMA user_version = 29;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    final cols1 = db2.db
        .select('PRAGMA table_info(photo_meta)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols1, contains('duration_ms'));
    db2.close();

    final db3 = AppDatabase.openAt(dbFile);
    final cols2 = db3.db
        .select('PRAGMA table_info(photo_meta)')
        .map((r) => r['name'] as String)
        .toSet();
    // 列不重复加
    expect(cols2, contains('duration_ms'));
    expect(cols2.length, cols1.length);
    db3.close();
  });
}