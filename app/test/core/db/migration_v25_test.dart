/// schema v25 迁移测试（agent_memory v1：KV 表存储用户忽略的清理方向指纹）。
///
/// 老库（v24）不含 agent_memory 表，openAt 升级后：
/// 1. agent_memory 表存在且可查询；
/// 2. 二次 openAt 幂等（表不重复建）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mig25');
    dbFile = File('${tmpDir!.path}/album.db');
  });

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  test('v24 老库 → 升 v25：agent_memory 表存在 + DAO roundtrip', () {
    // Start with v24, upgrade to v25
    final db = AppDatabase.openAt(dbFile);
    db.db.execute('PRAGMA user_version = 24;');
    db.close();

    // Open again triggers migration to v25
    final db2 = AppDatabase.openAt(dbFile);

    // agent_memory table exists
    final tables = db2.db
        .select("SELECT name FROM sqlite_master WHERE type='table' AND name='agent_memory'")
        .map((r) => r['name'] as String)
        .toList();
    expect(tables, contains('agent_memory'));

    // DAO roundtrip works
    db2.agentMemory.upsert('ignored:abc123', '重复截图');
    expect(db2.agentMemory.get('ignored:abc123'), '重复截图');

    expect(db2.db.select('PRAGMA user_version').first['user_version'],
        AppDatabase.schemaVersion);
    db2.close();
  });

  test('二次 openAt 幂等：表不重复建', () {
    final db = AppDatabase.openAt(dbFile);
    db.db.execute('PRAGMA user_version = 24;');
    db.close();

    final db2 = AppDatabase.openAt(dbFile);
    db2.agentMemory.upsert('k1', 'v1');
    db2.close();

    // Second open should not error or duplicate
    final db3 = AppDatabase.openAt(dbFile);
    expect(db3.agentMemory.get('k1'), 'v1');
    db3.close();
  });
}