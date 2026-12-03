/// openAt 健壮性测试：打开失败→DatabaseOpenException（中文文案、cause 不吞）、
/// 迁移整体事务（失败回滚不留半迁移 schema）、happy path + busy_timeout。
///
/// 迁移失败注入手法：CREATE TABLE IF NOT EXISTS 对同名表/视图静默跳过，
/// 不会抛错；只有让 v25 的 CREATE INDEX 撞上预埋同名表才必然抛错——
/// 链路=v23 建表（真 DDL）→v24 守卫跳过→v25 撞名抛错→整体回滚。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('dbopen');
    dbFile = File(
      '${tmpDir!.path}/album.db',
    );
  });

  tearDown(() {
    tmpDir?.deleteSync(recursive: true);
  });

  test('损坏文件：抛 DatabaseOpenException（中文文案，cause 为原始 SqliteException）', () {
    dbFile.writeAsBytesSync(List.filled(4096, 0x7f)); // 非 SQLite 头垃圾字节
    expect(
      () => AppDatabase.openAt(dbFile),
      throwsA(
        isA<DatabaseOpenException>()
            .having((e) => e.message, 'message', '资料库打不开')
            .having((e) => e.cause, 'cause', isA<SqliteException>()),
      ),
    );
  });

  test('迁移失败整体回滚：user_version 不前进且已执行版本的建表不留残', () {
    // 建满版库 → 回退 user_version 到 22 → 拆掉 v23/v25 要建的表 +
    // 预埋与 v25 索引同名的表（撞名雷）。
    final seed = AppDatabase.openAt(dbFile);
    seed.db.execute('DROP TABLE agent_session');
    seed.db.execute('DROP TABLE agent_memory');
    seed.db.execute('CREATE TABLE idx_agent_memory_updated(x)');
    seed.db.execute('PRAGMA user_version = 22;');
    seed.close();

    // 重开触发迁移：v23 建表成功 → v25 CREATE INDEX 撞名抛错 → 回滚。
    expect(
      () => AppDatabase.openAt(dbFile),
      throwsA(
        isA<DatabaseOpenException>().having(
          (e) => e.message,
          'message',
          '资料库打不开',
        ),
      ),
    );

    // 落盘核验：user_version 仍 22（未虚标 30），v23 已建的 agent_session
    // 已随事务回滚消失，撞名雷仍在（迁移前已提交，不受回滚影响）。
    final inspect = sqlite3.open(dbFile.path);
    expect(inspect.select('PRAGMA user_version').first['user_version'], 22);
    final leftover = inspect
        .select(
          "SELECT name FROM sqlite_master WHERE type='table' "
          "AND name IN ('agent_session','agent_memory')",
        )
        .map((r) => r['name'] as String)
        .toList();
    expect(leftover, isEmpty);
    final mine = inspect
        .select(
          "SELECT name FROM sqlite_master WHERE type='table' "
          "AND name='idx_agent_memory_updated'",
        )
        .map((r) => r['name'] as String)
        .toList();
    expect(mine, ['idx_agent_memory_updated']);
    inspect.close();
  });

  test('happy path：全新库正常打开、user_version 到位、busy_timeout 生效、幂等重开', () {
    final db = AppDatabase.openAt(dbFile);
    expect(
      db.db.select('PRAGMA user_version').first['user_version'],
      AppDatabase.schemaVersion,
    );
    expect(db.db.select('PRAGMA busy_timeout').first['timeout'], 5000);
    db.agentMemory.upsert('ignored:abc', '重复截图');
    expect(db.agentMemory.get('ignored:abc'), '重复截图');
    db.close();

    final db2 = AppDatabase.openAt(dbFile); // 幂等重开（表不重复建）
    expect(db2.agentMemory.get('ignored:abc'), '重复截图');
    db2.close();
  });
}
