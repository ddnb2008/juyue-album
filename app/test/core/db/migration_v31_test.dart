/// schema v31 迁移测试（2026-11-10 簇名溯源：name_src 列）。
///
/// 老库（v30）升级后：
/// 1. PRAGMA table_info 含 name_src 列（NOT NULL TEXT DEFAULT 'auto'）；
/// 2. 旧行 name_src 为 'auto'（保守策略：无法区分既有名字来源）；
/// 3. 二次 openAt 幂等（列不重复加）。
///
/// 新行为测试：
/// 4. setName(..., nameSrc: 'user') → row.name_src='user'；
/// 5. setName(..., nameSrc: 'auto') → row.name_src='auto'；
/// 6. replaceAll 不传 name_src → DEFAULT 'auto' 填充（不变行为回归）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig31');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  void seedV30(AppDatabase db) {
    // 真 v30：先删当前库带有的 name_src 列，再写入旧 schema 的簇行，
    // 最后把版本落在 30，让 openAt 真正走 v31 ALTER 分支。
    db.db.execute('ALTER TABLE cluster DROP COLUMN name_src');
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c1', '旧名字', 1, X'00000000', 1, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c2', NULL, 1, X'00000000', 0, 0)");
    db.db.execute('PRAGMA user_version = 30;');
    expect(
        db.db
            .select('PRAGMA table_info(cluster)')
            .any((r) => r['name'] == 'name_src'),
        isFalse,
        reason: '夹具必须是真 v30 缺列库');
  }

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  test('v30 老库 → 升 v31：name_src 列存在 + 旧行默认 auto', () {
    final db = AppDatabase.openAt(dbFile);
    seedV30(db);
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    // 列存在
    final cols = db2.db
        .select('PRAGMA table_info(cluster)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols, contains('name_src'));

    // 旧有名字的簇：name_src='auto'（保守策略）
    final c1 = db2.db
        .select("SELECT name_src FROM cluster WHERE cluster_id = 'c1'")
        .first;
    expect(c1['name_src'], 'auto');

    // 旧无名字的簇：name_src='auto'（DEFAULT 填充）
    final c2 = db2.db
        .select("SELECT name_src FROM cluster WHERE cluster_id = 'c2'")
        .first;
    expect(c2['name_src'], 'auto');

    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('二次 openAt 幂等：列不重复加', () {
    final db = AppDatabase.openAt(dbFile);
    seedV30(db);
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    final cols1 = db2.db
        .select('PRAGMA table_info(cluster)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols1, contains('name_src'));
    db2.close();

    final db3 = AppDatabase.openAt(dbFile);
    final cols2 = db3.db
        .select('PRAGMA table_info(cluster)')
        .map((r) => r['name'] as String)
        .toSet();
    // 列不重复加
    expect(cols2, contains('name_src'));
    expect(cols2.length, cols1.length);
    db3.close();
  });

  test('验收 M6/#152：真实 v30 缺列升级执行 ALTER，保留旧行并回填 auto', () {
    final db = AppDatabase.openAt(dbFile);
    seedV30(db);
    db.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    expect(upgraded.db.select('SELECT name_src FROM cluster ORDER BY cluster_id').map((r) => r['name_src']),
        ['auto', 'auto']);
    final col = upgraded.db.select('PRAGMA table_info(cluster)').singleWhere((r) => r['name'] == 'name_src');
    expect(col['type'], 'TEXT');
    expect(col['notnull'], 1);
    expect(col['dflt_value'], "'auto'");
    expect(
        upgraded.db
            .select("SELECT name FROM cluster WHERE cluster_id = 'c1'")
            .single['name'],
        '旧名字',
        reason: '真实 v31 ALTER 不得抹掉旧簇名');
  });

  for (final declaration in ['INTEGER NOT NULL DEFAULT 0', 'TEXT']) {
    test('验收 M6/#152：v31 迁移拒绝冒充 name_src 列（$declaration）并回滚版本', () {
      final db = AppDatabase.openAt(dbFile);
      db.db.execute('ALTER TABLE cluster DROP COLUMN name_src');
      db.db.execute('ALTER TABLE cluster ADD COLUMN name_src $declaration');
      db.db.execute('PRAGMA user_version = 30');
      db.close();

      expect(() => AppDatabase.openAt(dbFile),
          throwsA(isA<DatabaseOpenException>().having((e) => e.cause, 'cause', isA<StateError>())));
      final inspect = sqlite3.open(dbFile.path);
      addTearDown(inspect.close);
      expect(inspect.select('PRAGMA user_version').first['user_version'], 30);
    });
  }

  test('setName 带 nameSrc 参数：user 标记', () {
    final db = AppDatabase.openAt(dbFile);
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c1', NULL, 1, X'00000000', 0, 0)");

    db.clusterDao.setName('c1', '用户起的名字', nameSrc: 'user');

    final row = db.db
        .select("SELECT name, name_src FROM cluster WHERE cluster_id = 'c1'")
        .first;
    expect(row['name'], '用户起的名字');
    expect(row['name_src'], 'user');
    db.close();
  });

  test('setName 带 nameSrc 参数：auto 标记', () {
    final db = AppDatabase.openAt(dbFile);
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c1', NULL, 1, X'00000000', 0, 0)");

    db.clusterDao.setName('c1', '系统命名', nameSrc: 'auto');

    final row = db.db
        .select("SELECT name, name_src FROM cluster WHERE cluster_id = 'c1'")
        .first;
    expect(row['name'], '系统命名');
    expect(row['name_src'], 'auto');
    db.close();
  });

  test('新装直建路径：_schemaV6 DDL 直接含 name_src（MD-b3residual-b）', () {
    // 新装（from=0）走全链：v6 DDL 自带 name_src（NOT NULL DEFAULT 'auto'，
    // 与 v31 ALTER 形状逐字一致），v31 ALTER 守卫 _hasCol 命中即跳过。
    // 历史工件=DDL 缺列靠迁移补齐，功能等价；本锁钉住「DDL 与迁移终态
    // 一致」防再度漂移。
    final db = AppDatabase.openAt(dbFile);
    final col = db.db
        .select('PRAGMA table_info(cluster)')
        .firstWhere((r) => r['name'] == 'name_src');
    expect(col['type'], 'TEXT');
    expect(col['notnull'], 1);
    expect(col['dflt_value'], "'auto'");

    // DDL 直建路径的 DEFAULT 填充与迁移路径一致。
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c9', NULL, 1, X'00000000', 0, 0)");
    final row = db.db
        .select("SELECT name_src FROM cluster WHERE cluster_id = 'c9'")
        .first;
    expect(row['name_src'], 'auto');
    db.close();
  });

  test('replaceAll 不传 name_src → DEFAULT auto 填充（不变行为回归）', () {
    final db = AppDatabase.openAt(dbFile);
    // replaceAll 会 DELETE 全表再 INSERT，INSERT 语句不列 name_src → DEFAULT 填充
    db.clusterDao.replaceAll([
      (
        const ClusterRow(clusterId: 'c1', name: '继承的名字', size: 1, named: 1),
        Float32List(1),
        <(String, double)>[('p1', 0.1)],
      ),
    ]);

    final row = db.db
        .select("SELECT name, name_src FROM cluster WHERE cluster_id = 'c1'")
        .first;
    expect(row['name'], '继承的名字');
    expect(row['name_src'], 'auto'); // DEFAULT 填充
    db.close();
  });
}
