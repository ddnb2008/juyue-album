/// schema v34 迁移测试（2026-11-21 批 C：photo_meta 补 fp_size/fp_mtime
/// 重扫指纹列，NULL=未指纹化，升级零回填）。
///
/// 覆盖：
/// - v33 老库升级：表结构与新库逐字段一致、fp_* 全 NULL、行内容与行数
///   逐字段不变（证明零回填）、user_version=34；二次 openAt 幂等；
/// - 伪造 TEXT 指纹列被 _hasCol 拒且整事务回滚（版本停 33、第二列不存在）；
/// - DAO write/load 往返、重开库持久、500+ id 分片全命中、deleted=1 排除、
///   同值重复写幂等、thumb_path 随同查询带出；
/// - 负例守卫：未迁移老库直接 loadScanFingerprints 抛错（绝不静默全匹配）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:sqlite3/sqlite3.dart';

List<Map<String, Object?>> photoMetaTableInfo(AppDatabase db) => db.db
    .select('PRAGMA table_info(photo_meta)')
    .map((r) => <String, Object?>{
          for (final key in const ['name', 'type', 'notnull', 'dflt_value', 'pk'])
            key: r[key],
        })
    .toList();

/// 按列名比较表结构（忽略列顺序，ALTER TABLE ADD COLUMN 会追加到末尾）。
void expectSamePhotoMetaSchema(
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

/// 插入一行最小 photo_meta（必填列齐全，其余走表默认）。
void insertLegacyRow(AppDatabase db, String id, {int deleted = 0}) {
  db.db.execute(
    'INSERT INTO photo_meta (id, path, sha256, thumb_path, width, height, '
    'modality, time_source, deleted, created_at, file_name) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      id,
      '/tmp/$id.jpg',
      'sha-$id',
      '/tmp/thumbs/$id.jpg',
      100,
      200,
      'photo',
      'exif',
      deleted,
      1700000000000,
      '$id.jpg',
    ],
  );
}

/// 取老库全部行的关键内容快照（迁移不得改任何字段/行数）。
List<Object?> legacySnapshot(AppDatabase db) => db.db
    .select('SELECT id, path, sha256, thumb_path, width, height, modality, '
        'time_source, deleted, created_at, file_name FROM photo_meta ORDER BY id')
    .map((r) => [
          for (final key in const [
            'id',
            'path',
            'sha256',
            'thumb_path',
            'width',
            'height',
            'modality',
            'time_source',
            'deleted',
            'created_at',
            'file_name'
          ])
            r[key],
        ])
    .toList();

void seedV33(AppDatabase db, {int rows = 4}) {
  // v33 没有 fp_size/fp_mtime：DROP COLUMN 模拟现役老库（SQLite 3.54 支持）。
  db.db.execute('ALTER TABLE photo_meta DROP COLUMN fp_size');
  db.db.execute('ALTER TABLE photo_meta DROP COLUMN fp_mtime');
  for (var i = 0; i < rows; i++) {
    insertLegacyRow(db, 'p${i.toString().padLeft(4, '0')}',
        deleted: i == rows - 1 ? 1 : 0);
  }
  db.db.execute('PRAGMA user_version = 33;');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late File dbFile;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mig34');
    dbFile = File('${tmp.path}/album.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('v33 老库 → 升 v34：表结构与新库逐字段一致，user_version=34', () {
    final old = AppDatabase.openAt(dbFile);
    seedV33(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh.db'));
    addTearDown(fresh.close);

    expectSamePhotoMetaSchema(
        photoMetaTableInfo(upgraded), photoMetaTableInfo(fresh));
    expect(upgraded.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    expect(AppDatabase.schemaVersion, 36);
  });

  test('v33 老库 → 升 v34：fp_* 全 NULL、行内容与行数零改（证明零回填）', () {
    final old = AppDatabase.openAt(dbFile);
    seedV33(old, rows: 7);
    final before = legacySnapshot(old);
    old.close();

    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);

    final rows = upgraded.db.select(
        'SELECT fp_size, fp_mtime FROM photo_meta ORDER BY id');
    expect(rows.length, before.length, reason: '迁移不得增删行');
    for (final r in rows) {
      expect(r['fp_size'], isNull, reason: '旧行 fp_size 必须为 NULL（零回填）');
      expect(r['fp_mtime'], isNull, reason: '旧行 fp_mtime 必须为 NULL（零回填）');
    }
    expect(legacySnapshot(upgraded), before,
        reason: '既有行内容必须逐字段不变');
  });

  test('新装库 photo_meta 含两列且 NULL 默认（INTEGER，非 NOT NULL）', () {
    final fresh = AppDatabase.openAt(File('${tmp.path}/fresh34.db'));
    addTearDown(fresh.close);

    final info = photoMetaTableInfo(fresh);
    for (final name in const ['fp_size', 'fp_mtime']) {
      final col = info.firstWhere((r) => r['name'] == name);
      expect(col['type'], 'INTEGER');
      expect(col['notnull'], 0);
      expect(col['dflt_value'], isNull);
    }
  });

  test('二次 openAt 幂等：列不重复加、已写指纹不被覆盖、NULL 行仍 NULL', () {
    final old = AppDatabase.openAt(dbFile);
    seedV33(old);
    old.close();

    final first = AppDatabase.openAt(dbFile);
    final cols1 = photoMetaTableInfo(first);
    first.photoMeta.writeScanFingerprint('p0000', 12345, 1700000000);
    first.close();

    final second = AppDatabase.openAt(dbFile);
    addTearDown(second.close);
    expect(photoMetaTableInfo(second), cols1, reason: '列结构不因重复迁移变化');
    final stored = second.photoMeta.loadScanFingerprints(['p0000', 'p0001']);
    expect(stored['p0000']?.size, 12345,
        reason: '二次迁移不得覆盖已写入指纹');
    expect(stored['p0000']?.mtimeSec, 1700000000);
    expect(stored['p0001']?.size, isNull, reason: '未写入行保持 NULL');
    expect(second.db.select('PRAGMA user_version').first['user_version'], 36);
  });

  test('错误列类型（TEXT）被 _hasCol 拒且整事务回滚：版本停 33、第二列不存在', () {
    final old = AppDatabase.openAt(dbFile);
    seedV33(old);
    // 伪造 fp_size 为 TEXT；fp_mtime 缺席。迁移应抛错并回滚整个事务。
    old.db.execute('ALTER TABLE photo_meta ADD COLUMN fp_size TEXT');
    old.close();

    expect(
        () => AppDatabase.openAt(dbFile),
        throwsA(isA<DatabaseOpenException>()
            .having((e) => e.cause, 'cause', isA<StateError>())));
    final inspect = sqlite3.open(dbFile.path);
    addTearDown(inspect.close);
    expect(inspect.select('PRAGMA user_version').first['user_version'], 33,
        reason: '迁移失败后 user_version 必须停留在 33，不得虚标');
    final cols = inspect.select('PRAGMA table_info(photo_meta)');
    expect(cols.any((r) => r['name'] == 'fp_mtime'), isFalse,
        reason: '事务回滚不得留下半迁移（第一列之后追加的列必须不存在）');
  });

  test('DAO 往返：写后读、重开库持久、同值重复写幂等、thumb_path 同查询带出', () {
    final db = AppDatabase.openAt(dbFile);
    insertLegacyRow(db, 'p0000', deleted: 0);
    db.photoMeta.writeScanFingerprint('p0000', 987654321, 1700000123);
    var loaded = db.photoMeta.loadScanFingerprints(['p0000']);
    expect(loaded['p0000']?.size, 987654321);
    expect(loaded['p0000']?.mtimeSec, 1700000123);
    expect(loaded['p0000']?.thumbPath, '/tmp/thumbs/p0000.jpg',
        reason: 'thumb_path 必须随指纹同一查询带出供 T2 守卫使用');

    // 同值重写幂等（同 UPDATE，无副作用）。
    db.photoMeta.writeScanFingerprint('p0000', 987654321, 1700000123);
    loaded = db.photoMeta.loadScanFingerprints(['p0000']);
    expect(loaded['p0000']?.size, 987654321);
    expect(loaded['p0000']?.mtimeSec, 1700000123);
    db.close();

    final reopened = AppDatabase.openAt(dbFile);
    addTearDown(reopened.close);
    final after = reopened.photoMeta.loadScanFingerprints(['p0000']);
    expect(after['p0000']?.size, 987654321,
        reason: '重开库后指纹必须持久');
    expect(after['p0000']?.mtimeSec, 1700000123);
  });

  test('DAO 批量：500+ id 分片全命中，deleted=1 行排除，缺失 id 不返回', () {
    final db = AppDatabase.openAt(dbFile);
    const n = 503;
    final ids = <String>[];
    for (var i = 0; i < n; i++) {
      final id = 'p${i.toString().padLeft(4, '0')}';
      ids.add(id);
      insertLegacyRow(db, id, deleted: i == n - 1 ? 1 : 0);
      if (i < n - 1) {
        db.photoMeta
            .writeScanFingerprint(id, 1000 + i, 1700000000 + i);
      }
    }
    final loaded = db.photoMeta.loadScanFingerprints([...ids, 'missing']);
    expect(loaded.length, n - 1,
        reason: 'deleted=1 与不存在的 id 都不得出现在结果中');
    for (var i = 0; i < n - 1; i++) {
      final fp = loaded[ids[i]];
      expect(fp?.size, 1000 + i, reason: '分片第 $i 项必须命中');
      expect(fp?.mtimeSec, 1700000000 + i);
    }
    expect(loaded.containsKey(ids.last), isFalse,
        reason: 'deleted=1 行必须排除（回收站不参与短路）');
    expect(loaded.containsKey('missing'), isFalse);
  });

  test('负例守卫：未迁移老库直接 loadScanFingerprints 抛错，绝不静默全匹配', () {
    final old = AppDatabase.openAt(dbFile);
    seedV33(old); // v33 老库，fp_* 两列不存在
    expect(() => old.photoMeta.loadScanFingerprints(['p0000']), throwsA(anything),
        reason: '缺列时必须抛错，不能把 NULL/缺列当指纹命中导致全量跳过');
    old.close();
  });
}
