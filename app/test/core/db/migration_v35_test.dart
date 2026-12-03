/// schema v35 迁移测试（2026-11-25 review-fix-1：person 补 user_touched，
/// 用户显式拆分/合并标记，旧行统一 0）。
///
/// 覆盖：
/// - v34 老库升级：person 表结构与新库逐字段一致、旧行 user_touched=0、
///   user_version=35；二次 openAt 幂等；
/// - 默认值 '0' 由 SQL 建列/ALTER 给出（_hasCol 不校默认值，单独断言）；
/// - 伪造 TEXT 列 / NOT NULL 不符被拒且整事务回滚（版本停 34）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:sqlite3/sqlite3.dart';

List<Map<String, Object?>> personTableInfo(Database db) => db
    .select('PRAGMA table_info(person)')
    .map((r) => <String, Object?>{
          for (final key in const ['name', 'type', 'notnull', 'dflt_value', 'pk'])
            key: r[key],
        })
    .toList();

/// 按列名比较表结构（ALTER ADD COLUMN 把新列追加到末尾）。
void expectSamePersonSchema(
    List<Map<String, Object?>> upgraded, List<Map<String, Object?>> fresh) {
  expect(upgraded.length, fresh.length, reason: '列数必须相同');
  final freshByName = {for (final r in fresh) r['name'] as String: r};
  for (final u in upgraded) {
    final name = u['name'] as String;
    expect(freshByName.containsKey(name), isTrue,
        reason: '升级后的列 $name 必须在新库中存在');
    expect(u, freshByName[name], reason: '列 $name 的属性必须逐字段一致');
  }
}

void seedV34(AppDatabase db, {int rows = 3}) {
  // v34 没有 user_touched：DROP COLUMN 模拟现役老库（SQLite 3.54 支持）。
  db.db.execute('ALTER TABLE person DROP COLUMN user_touched');
  for (var i = 0; i < rows; i++) {
    db.db.execute(
        'INSERT INTO person (id, name, centroid, size, created_at, updated_at) '
        "VALUES ('p${i.toString().padLeft(4, '0')}', NULL, ?, 1, 0, 0)",
        [List<int>.filled(2048, 0)]);
  }
  db.db.execute('PRAGMA user_version = 34;');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late File dbFile;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mig35');
    dbFile = File('${tmp.path}/album.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('v34 老库 → 升 v35：person 结构与新库逐字段一致，user_version=36', () {
    final old = AppDatabase.openAt(dbFile);
    seedV34(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh.db'));
    addTearDown(fresh.close);

    expectSamePersonSchema(personTableInfo(upgraded.db), personTableInfo(fresh.db));
    expect(upgraded.db.select('PRAGMA user_version').first['user_version'], 36);
    expect(AppDatabase.schemaVersion, 36);
  });

  test('旧行 user_touched=0：历史拆分无从识别，不误冻结', () {
    final old = AppDatabase.openAt(dbFile);
    seedV34(old, rows: 5);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final rows = upgraded.db.select('SELECT id, user_touched FROM person ORDER BY id');
    expect(rows.length, 5);
    for (final r in rows) {
      expect(r['user_touched'], 0, reason: '旧行必须保守落 0');
    }
    expect(upgraded.faceDao.listPersons().every((p) => p.userTouched == false), isTrue);
  });

  test('新装库与升库库的 user_touched 默认值均为 0（INTEGER NOT NULL）', () {
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh35.db'));
    addTearDown(fresh.close);
    final col = personTableInfo(fresh.db).firstWhere((r) => r['name'] == 'user_touched');
    expect(col['type'], 'INTEGER');
    expect(col['notnull'], 1);
    expect(col['dflt_value'], anyOf(0, '0'));

    final old = AppDatabase.openAt(dbFile);
    seedV34(old);
    old.close();
    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final upgradedCol = personTableInfo(upgraded.db)
        .firstWhere((r) => r['name'] == 'user_touched');
    expect(upgradedCol, col, reason: '升库列属性与新库逐字段一致（含默认值）');
    final dflt = personTableInfo(upgraded.db)
        .firstWhere((r) => r['name'] == 'user_touched')['dflt_value'];
    expect(dflt, anyOf(0, '0'));
  });

  test('二次 openAt 幂等：列不重复、已置位标记不被覆盖', () {
    final old = AppDatabase.openAt(dbFile);
    seedV34(old);
    old.close();

    final first = AppDatabase.openAt(dbFile);
    final cols1 = personTableInfo(first.db);
    first.faceDao.markPersonUserTouched('p0000');
    first.close();

    final second = AppDatabase.openAt(dbFile);
    addTearDown(second.close);
    expect(personTableInfo(second.db), cols1, reason: '列结构不因重复迁移变化');
    final p = second.faceDao.listPersons().firstWhere((r) => r.id == 'p0000');
    expect(p.userTouched, isTrue, reason: '已置位标记不得被二次迁移覆盖');
    expect(second.db.select('PRAGMA user_version').first['user_version'], 36);
  });

  test('伪列类型（TEXT）被 _hasCol 拒且整事务回滚：版本停 34、默认值不被伪造', () {
    final old = AppDatabase.openAt(dbFile);
    seedV34(old);
    old.db.execute('ALTER TABLE person ADD COLUMN user_touched TEXT');
    old.close();

    expect(() => AppDatabase.openAt(dbFile),
        throwsA(isA<DatabaseOpenException>().having((e) => e.cause, 'cause', isA<StateError>())));
    final inspect = sqlite3.open(dbFile.path);
    addTearDown(inspect.close);
    expect(inspect.select('PRAGMA user_version').first['user_version'], 34,
        reason: '迁移失败后 user_version 必须停留在 34，不得虚标');
    final col = inspect.select('PRAGMA table_info(person)')
        .firstWhere((r) => r['name'] == 'user_touched');
    expect(col['dflt_value'], isNull, reason: '伪造列不得被迁移改写');
  });
}
