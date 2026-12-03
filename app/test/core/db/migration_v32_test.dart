/// schema v32 迁移测试（2026-11-11 墓碑来源：deleted_reason 列）。
///
/// 老库（v31）升级后：
/// 1. PRAGMA table_info 含 deleted_reason 列，与新库表结构逐字段一致；
/// 2. 旧 deleted=2 墓碑回填 'user'（保守不复活）；
/// 3. 活行/回收站行不带用户隐藏标记（WHERE deleted=2 守卫）；
/// 4. 二次 openAt 幂等，已标注的 external 墓碑不被覆盖。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:sqlite3/sqlite3.dart';

List<Map<String, Object?>> tableInfo(AppDatabase db) => db.db
    .select('PRAGMA table_info(photo_meta)')
    .map((r) => <String, Object?>{
          for (final key in const ['name', 'type', 'notnull', 'dflt_value', 'pk'])
            key: r[key],
        })
    .toList();

String? reason(AppDatabase db, String id) => db.db
    .select('SELECT deleted_reason FROM photo_meta WHERE id = ?', [id])
    .first['deleted_reason'] as String?;

void seedV31(AppDatabase db) {
  // v31 没有 deleted_reason：DROP COLUMN 模拟现役老库（SQLite 3.54 支持）。
  db.db.execute('ALTER TABLE photo_meta DROP COLUMN deleted_reason');
  for (final row in <(String, int, int?)>[
    ('live', 0, null),
    ('trash', 1, 4102444800000), // 2100 年：不会被开库时的 30 天清理误伤
    ('legacy_tombstone', 2, 2),
    ('user_hidden', 2, null),
  ]) {
    db.db.execute(
        'INSERT INTO photo_meta(id, path, sha256, modality, time_source, '
        'width, height, deleted, deleted_at, created_at) '
        'VALUES (?, ?, ?, ?, ?, 1, 1, ?, ?, 0)',
        [row.$1, '/${row.$1}.jpg', 's-${row.$1}', 'photo', 'exif',
         row.$2, row.$3]);
  }
  db.db.execute('PRAGMA user_version = 31;');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late File dbFile;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mig32');
    dbFile = File('${tmp.path}/album.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('v31 老库 → 升 v32：列结构对新库、旧墓碑回填 user、版本号对齐',
      () async {
    final old = AppDatabase.openAt(dbFile);
    seedV31(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh.db'));
    addTearDown(fresh.close);

    // 列顺序比较：DROP COLUMN + ADD COLUMN 重建会把 deleted_reason 挪到
    // 表尾（v34 起 fp_* 也在表尾），故按列名逐字段比较而非位置比较。
    final freshByName = {for (final c in tableInfo(fresh)) c['name'] as String: c};
    final upgradedInfo = tableInfo(upgraded);
    expect(upgradedInfo.length, freshByName.length,
        reason: '升级后的 photo_meta 列数必须与新库一致');
    for (final c in upgradedInfo) {
      expect(freshByName.containsKey(c['name']), isTrue,
          reason: '升级后列 ${c['name']} 必须在新库中存在');
      expect(c, freshByName[c['name']],
          reason: '列 ${c['name']} 的属性必须逐字段一致');
    }
    expect(reason(upgraded, 'live'), isNull);
    expect(reason(upgraded, 'trash'), isNull,
        reason: '回收站行仍是 deleted=1，不带墓碑来源');
    expect(
        upgraded.db
            .select("SELECT deleted FROM photo_meta WHERE id = 'trash'")
            .first['deleted'],
        1);
    expect(reason(upgraded, 'legacy_tombstone'),
        PhotoMetaDao.deletedReasonUser);
    expect(reason(upgraded, 'user_hidden'), PhotoMetaDao.deletedReasonUser);
    expect(upgraded.photoMeta.externallyMissingTombstonedIds(), isEmpty,
        reason: '来源不明旧墓碑按用户隐藏回填，绝不自动复活');
    expect(upgraded.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    expect(AppDatabase.schemaVersion, 36);
  });

  test('验收 M5/#30：fresh-v32 与老库升级都由迁移建立 clock_guard 表', () {
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh32.db'));
    addTearDown(fresh.close);
    final old = AppDatabase.openAt(dbFile);
    seedV31(old);
    old.close();
    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);

    for (final db in [fresh, upgraded]) {
      final sql = db.db
          .select("SELECT sql FROM sqlite_master WHERE type = 'table' "
              "AND name = 'clock_guard'")
          .map((r) => r['sql'] as String?)
          .toList();
      expect(sql, hasLength(1));
      expect(sql.single, contains('v32 正式迁移'),
          reason: '必须由 v32 正式迁移建表，不能由 DAO 懒建冒充');
      expect(db.db.select('PRAGMA table_info(clock_guard)')
          .map((r) => r['name'] as String), ['id', 'last_seen_ms']);
    }
  });

  for (final declaration in ['INTEGER', "TEXT NOT NULL DEFAULT 'user'"]) {
    test('验收 M6/#152：v32 迁移拒绝冒充 deleted_reason 列（$declaration）', () {
      final old = AppDatabase.openAt(dbFile);
      old.db.execute('ALTER TABLE photo_meta DROP COLUMN deleted_reason');
      old.db.execute('ALTER TABLE photo_meta ADD COLUMN deleted_reason $declaration');
      old.db.execute('PRAGMA user_version = 31');
      old.close();
      expect(() => AppDatabase.openAt(dbFile),
          throwsA(isA<DatabaseOpenException>().having((e) => e.cause, 'cause', isA<StateError>())));
      final inspect = sqlite3.open(dbFile.path);
      addTearDown(inspect.close);
      expect(inspect.select('PRAGMA user_version').first['user_version'], 31);
    });
  }

  test('二次 openAt 幂等：列不重复加、external 来源不被回填覆盖', () async {
    final old = AppDatabase.openAt(dbFile);
    seedV31(old);
    old.close();

    final first = AppDatabase.openAt(dbFile);
    final cols1 = tableInfo(first);
    first.photoMeta.tombstoneMissing(['live']);
    expect(reason(first, 'live'), PhotoMetaDao.deletedReasonExternal);
    first.close();

    final second = AppDatabase.openAt(dbFile);
    addTearDown(second.close);
    expect(tableInfo(second), cols1, reason: '列结构不因重复迁移变化');
    expect(reason(second, 'live'), PhotoMetaDao.deletedReasonExternal,
        reason: 'WHERE deleted_reason IS NULL 守卫不得覆盖已标注来源');
    expect(reason(second, 'legacy_tombstone'),
        PhotoMetaDao.deletedReasonUser);
    expect(second.photoMeta.externallyMissingTombstonedIds(), {'live'});
  });

  test('F9：正式迁移与 DAO 懒建双路列形状/回填语义收敛', () {
    void writeLegacy(File file, {required bool migrated}) {
      final db = AppDatabase.openAt(file);
      db.db.execute('ALTER TABLE photo_meta DROP COLUMN deleted_reason');
      db.db.execute(
          'INSERT INTO photo_meta(id, path, sha256, modality, time_source, '
          'width, height, deleted, deleted_at, created_at) '
          "VALUES ('old', '/old.jpg', 's-old', 'photo', 'exif', "
          '1, 1, 2, 2, 0)');
      // 正式迁移臂停在 v31；懒建臂伪装成「已 v32 但列缺失」的旧库，
      // openAt 跳过版本迁移，DAO 调用时必然走 _ensureDeletedReasonColumn。
      db.db.execute(
          'PRAGMA user_version = ${migrated ? 31 : AppDatabase.schemaVersion}');
      db.close();
    }

    final migratedFile = File('${tmp.path}/migrated.db');
    final lazyFile = File('${tmp.path}/lazy.db');
    writeLegacy(migratedFile, migrated: true);
    writeLegacy(lazyFile, migrated: false);

    final migrated = AppDatabase.openAt(migratedFile);
    addTearDown(migrated.close);
    // openAt 的 purgeExpired 会先行懒建列，故用裸 sqlite3 句柄直接挂 DAO，
    // 断言前态真正缺列后才触发懒建，避免正式迁移抢跑。
    final raw = sqlite3.open(lazyFile.path);
    expect(raw.select('PRAGMA table_info(photo_meta)')
        .any((r) => r['name'] == 'deleted_reason'), isFalse,
        reason: '前态必须是真正缺列');
    PhotoMetaDao(raw).markDeleted(const []);
    raw.close();
    final lazy = AppDatabase.openAt(lazyFile);
    addTearDown(lazy.close);
    expect(tableInfo(lazy), tableInfo(migrated),
        reason: '懒建列必须与 v32 正式迁移逐字段一致');
    expect(reason(lazy, 'old'), PhotoMetaDao.deletedReasonUser);
    expect(reason(migrated, 'old'), PhotoMetaDao.deletedReasonUser);
    expect(lazy.photoMeta.externallyMissingTombstonedIds(), isEmpty);
    expect(migrated.photoMeta.externallyMissingTombstonedIds(), isEmpty);
  });
}
