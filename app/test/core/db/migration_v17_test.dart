/// schema v17 迁移测试（2026-09-19 向量模型切换 WeMM→tongyi 空间）。
///
/// 语义与 v16 同构：visual_vec 存在非当前模型名旧行 → 清理全部向量
/// 派生表；当前模型行不动；幂等。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig17');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  void seedDerived(AppDatabase db, String model) {
    db.db.execute(
        "INSERT INTO visual_vec(photo_id, vec, dim, model, created_at) "
        "VALUES ('p1', x'00000000', 1, '$model', 0)");
    db.db.execute(
        "INSERT INTO event_index(key, type, name, text, n_photos, vec, idx_hash) "
        "VALUES ('k1', 'event', 'n', 't', 1, x'00', 'h')");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, created_at) "
        "VALUES ('c1', 1, x'00000000', 0)");
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) "
        "VALUES ('p1', 'c1', 0.1)");
    db.db.execute(
        "INSERT INTO dedup_merge(member_id, keep_id, stage, created_at) "
        "VALUES ('dm1', 'p0', 's1', 0)"); // dm1≠p1：v19 会删 dedup 成员向量
    db.db.execute(
        "INSERT INTO photo_tag(photo_id, main_tag, created_at) VALUES ('p1', 3, 0)");
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  int count(AppDatabase db, String table) =>
      db.db.select('SELECT COUNT(*) c FROM $table').first['c'] as int;

  test('v16 库带 WeMM 旧行 → 升 v17 清派生表 + user_version=17', () {
    final db = AppDatabase.openAt(dbFile);
    seedDerived(db, 'WeMM');
    db.db.execute('PRAGMA user_version = 16;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    for (final t in [
      'visual_vec', 'event_index', 'cluster', 'photo_cluster',
      'dedup_merge', 'photo_tag',
    ]) {
      expect(count(db2, t), 0, reason: '$t 应被清理');
    }
    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('当前模型（TongyiPlus）行不动；二次打开幂等', () {
    final db = AppDatabase.openAt(dbFile);
    seedDerived(db, AppConfig.embeddingModel);
    db.db.execute('PRAGMA user_version = 16;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    expect(count(db2, 'visual_vec'), 1);
    expect(count(db2, 'event_index'), 1);
    db2.close();

    final db3 = AppDatabase.openAt(dbFile);
    expect(count(db3, 'visual_vec'), 1);
    db3.close();
  });
}
