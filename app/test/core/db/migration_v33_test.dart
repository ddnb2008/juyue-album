/// schema v33 迁移测试（2026-11-18 b3-cluster-radius-gate：cluster 表补 embed_fp 列）。
///
/// 老库（v32）升级后：
/// 1. PRAGMA table_info(cluster) 与新库逐字段一致；
/// 2. 旧行 embed_fp=''（默认空串=未知/未重聚）；
/// 3. 新装库列存在且默认空串；
/// 4. 二次 openAt 幂等；
/// 5. 错误列类型（INTEGER）被 _hasCol 拒且 user_version 停留 32。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:sqlite3/sqlite3.dart';

List<Map<String, Object?>> clusterTableInfo(AppDatabase db) => db.db
    .select('PRAGMA table_info(cluster)')
    .map((r) => <String, Object?>{
          for (final key in const ['name', 'type', 'notnull', 'dflt_value', 'pk'])
            key: r[key],
        })
    .toList();

/// 按列名比较表结构（忽略列顺序，ALTER TABLE ADD COLUMN 会追加到末尾）。
void expectSameClusterSchema(
    List<Map<String, Object?>> upgraded, List<Map<String, Object?>> fresh) {
  expect(upgraded.length, fresh.length, reason: '列数必须相同');
  final freshByName = {for (final r in fresh) r['name'] as String: r};
  for (final u in upgraded) {
    final name = u['name'] as String;
    expect(freshByName.containsKey(name), isTrue,
        reason: '升级后的列 $name 必须在新库中存在');
    expect(u, freshByName[name],
        reason: '列 $name 的属性必须逐字段一致');
  }
}

String? embedFp(AppDatabase db, String clusterId) => db.db
    .select('SELECT embed_fp FROM cluster WHERE cluster_id = ?', [clusterId])
    .first['embed_fp'] as String?;

void seedV32(AppDatabase db) {
  // v32 没有 embed_fp：DROP COLUMN 模拟现役老库（SQLite 3.54 支持）。
  // 注意：v32 的 cluster 表已含 rep_photo_id（v11 加）与 name_src（v31 加）。
  db.db.execute('ALTER TABLE cluster DROP COLUMN embed_fp');
  // 插入两行旧簇数据验证迁移后默认值（centroid 用 hex 字面量，避免 Float32List 绑定问题）。
  db.db.execute(
      "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, name_src) "
      "VALUES ('d0001', '合成簇名一', 3, X'00000000', 0, 0, 'p001', 'auto')");
  db.db.execute(
      "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, name_src) "
      "VALUES ('s0042', '合成簇名二', 5, X'00000000', 1, 1000, 'p002', 'user')");
  db.db.execute('PRAGMA user_version = 32;');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late File dbFile;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mig33');
    dbFile = File('${tmp.path}/album.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('v32 老库 → 升 v33：cluster 表结构与新库逐字段一致', () {
    final old = AppDatabase.openAt(dbFile);
    seedV32(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh.db'));
    addTearDown(fresh.close);

    expectSameClusterSchema(clusterTableInfo(upgraded), clusterTableInfo(fresh));
    expect(upgraded.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
  });

  test('v32 老库 → 升 v33：旧行 embed_fp 默认空串（=未知/未重聚）', () {
    final old = AppDatabase.openAt(dbFile);
    seedV32(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);

    expect(embedFp(upgraded, 'd0001'), '',
        reason: '旧行 embed_fp 必须默认空串（=未知/未重聚）');
    expect(embedFp(upgraded, 's0042'), '',
        reason: '旧行 embed_fp 必须默认空串（=未知/未重聚）');
  });

  test('新装库 cluster 表含 embed_fp 列且默认空串', () {
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh33.db'));
    addTearDown(fresh.close);

    final info = clusterTableInfo(fresh);
    final embedFpCol = info.firstWhere((r) => r['name'] == 'embed_fp');
    expect(embedFpCol['type'], 'TEXT');
    expect(embedFpCol['notnull'], 1);
    expect(embedFpCol['dflt_value'], "''");
  });

  test('二次 openAt 幂等：列不重复加、旧行 embed_fp 不被覆盖', () {
    final old = AppDatabase.openAt(dbFile);
    seedV32(old);
    old.close();

    final first = AppDatabase.openAt(dbFile);
    final cols1 = clusterTableInfo(first);
    // 写入非空指纹验证二次迁移不覆盖。
    first.db.execute(
        "UPDATE cluster SET embed_fp = 'TongyiPlus|d|1152' WHERE cluster_id = 'd0001'");
    expect(embedFp(first, 'd0001'), 'TongyiPlus|d|1152');
    first.close();

    final second = AppDatabase.openAt(dbFile);
    addTearDown(second.close);
    expect(clusterTableInfo(second), cols1,
        reason: '列结构不因重复迁移变化');
    expect(embedFp(second, 'd0001'), 'TongyiPlus|d|1152',
        reason: '二次迁移不得覆盖已写入的非空指纹');
    expect(embedFp(second, 's0042'), '',
        reason: '未写入的旧行保持默认空串');
  });

  test('错误列类型（INTEGER）被 _hasCol 拒且 user_version 停留 32', () {
    final old = AppDatabase.openAt(dbFile);
    old.db.execute('ALTER TABLE cluster DROP COLUMN embed_fp');
    old.db.execute(
        'ALTER TABLE cluster ADD COLUMN embed_fp INTEGER NOT NULL DEFAULT 0');
    old.db.execute('PRAGMA user_version = 32');
    old.close();

    expect(() => AppDatabase.openAt(dbFile),
        throwsA(isA<DatabaseOpenException>()
            .having((e) => e.cause, 'cause', isA<StateError>())));
    final inspect = sqlite3.open(dbFile.path);
    addTearDown(inspect.close);
    expect(inspect.select('PRAGMA user_version').first['user_version'], 32,
        reason: '迁移失败后 user_version 必须停留在 32，不得虚标');
  });
}
