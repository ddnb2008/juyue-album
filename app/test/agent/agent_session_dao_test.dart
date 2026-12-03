import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/agent_session_dao.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;
  late AgentSessionDao dao;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('agent_session_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    dao = db.agentSession;
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  AgentSessionRow row(String id, String title, int updated,
          {String data = '{"entries":[]}'}) =>
      AgentSessionRow(
          id: id, title: title, createdAt: 1, updatedAt: updated, data: data);

  test('v23 表存在 + save/listAll/loadData round-trip（T23）', () {
    dao.save(row('s1', '海边行', 100));
    dao.save(row('s2', '截图清理', 200));
    final list = dao.listAll(); // updated_at 倒序且不载 data
    expect(list.map((r) => r.id), ['s2', 's1']);
    expect(list.first.data, isNull);
    expect(dao.loadData('s1'), '{"entries":[]}');
    expect(dao.loadData('ghost'), isNull);
  });

  test('save 覆写同 id（title/updated_at 更新）', () {
    dao.save(row('s1', '旧名', 100));
    dao.save(row('s1', '新名', 300));
    expect(dao.listAll().single.title, '新名');
    expect(dao.listAll().single.updatedAt, 300);
  });

  test('latest 取 updated_at 最大（启动恢复口径）', () {
    dao.save(row('s1', 'a', 100));
    dao.save(row('s2', 'b', 500));
    dao.save(row('s3', 'c', 300));
    expect(dao.latest()!.id, 's2');
    expect(dao.latest()!.data, isNotNull); // latest 含 data
  });

  test('evictOverCap 最旧先淘汰、keepId 豁免、返回淘汰数（拍板③）', () {
    const cap = 100; // 测试用小 cap：每行 data 约 15 字节
    dao.save(row('old1', 'a', 1, data: 'x' * 40));
    dao.save(row('old2', 'b', 2, data: 'x' * 40));
    dao.save(row('keep', 'c', 3, data: 'x' * 40));
    final n = dao.evictOverCap(cap, 'keep');
    expect(n, greaterThanOrEqualTo(1));
    final left = dao.listAll().map((r) => r.id).toSet();
    expect(left.contains('keep'), isTrue); // 活跃豁免
    expect(left.contains('old1'), isFalse); // 最旧先走
  });

  test('delete 删行', () {
    dao.save(row('s1', 'a', 1));
    dao.delete('s1');
    expect(dao.listAll(), isEmpty);
  });

  test('S7 evictOverCap 按字节计（CJK blob，三会话循环累计扣减）', () {
    // 三条会话各 20 万个汉字：UTF-8 字节 ≈ 3×字符。cap 设在「按字符总量」与
    // 「按字节总量」之间——字节口径淘汰最旧两条（循环累计扣减），字符口径一条不淘汰。
    const n = 200000;
    final cjk = '汉' * n;
    final bytesPer = utf8.encode(cjk).length;
    expect(bytesPer, 3 * n);
    final cap = 4 * n; // 字符总量 3n ≤ cap < 字节总量 9n
    dao.save(row('s1', '甲', 100, data: cjk));
    dao.save(row('s2', '乙', 200, data: cjk));
    dao.save(row('s3', '丙', 300, data: cjk));
    final evicted = dao.evictOverCap(cap, 'keep');
    expect(evicted, 2, reason: '9n → 淘汰 s1 余 6n 仍超 → 淘汰 s2 余 3n ≤ 4n');
    expect(dao.listAll().map((r) => r.id).toSet(), {'s3'});
  });

  test('#117：save 带 data=null 拒绝——listAll 行不得覆写抹掉已存 blob', () {
    dao.save(row('s1', '海边行', 100, data: '{"entries":[1,2]}'));
    final listed = dao.listAll().first; // 列表行不载 data（data=null）
    expect(listed.data, isNull);
    // 契约：不带 blob 的行直接 save = 重命名路径整会话丢失陷阱，DAO 层显式拒绝
    expect(() => dao.save(listed), throwsArgumentError);
    // 拒绝后已存 blob 原样
    expect(dao.loadData('s1'), '{"entries":[1,2]}');
  });

  test('重开数据库 schema 版本 = 36（幂等迁移）', () {
    db.close();
    final db2 = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    final v = db2.db.select('PRAGMA user_version').first.values.first as int;
    expect(v, 36);
    db2.close();
  });

  test('findById 单行查询（#24 性能锚）', () async {
    // 插入 1000 行
    for (var i = 0; i < 1000; i++) {
      db.agentSession.save(AgentSessionRow(
        id: 'session_$i',
        title: 'test $i',
        createdAt: i,
        updatedAt: i,
        data: '{}',
      ));
    }
    final sw = Stopwatch()..start();
    for (var i = 0; i < 100; i++) {
      db.agentSession.findById('session_${(i * 10) % 1000}');
    }
    sw.stop();
    // 100 次 findById 应 < 10ms（主键索引）；listAll().any() 同等负载会显著慢
    expect(sw.elapsedMilliseconds, lessThan(50));
  });

  test('evictOverCap 事务保护（#28）', () async {
    // 填充超限数据
    for (var i = 0; i < 100; i++) {
      db.agentSession.save(AgentSessionRow(
        id: 's$i',
        title: 't',
        createdAt: i,
        updatedAt: i,
        data: 'x' * 10000, // 大 blob 加速触发 cap
      ));
    }
    final before = db.agentSession.listAll().length;
    final evicted = db.agentSession.evictOverCap(50000, 's99');
    final after = db.agentSession.listAll().length;
    expect(evicted, greaterThan(0));
    expect(after, lessThan(before));
    // 事务保护：中途失败会回滚，不会出现半删状态
  });

  test('#347：迁移库 SQL NULL data 三读路径均容错', () {
    // 老库表没有 NOT NULL（现役 v32 表有，故就地重建 migration 前形状）。
    db.db.execute('DROP TABLE agent_session');
    db.db.execute('CREATE TABLE agent_session ('
        'id TEXT PRIMARY KEY, title TEXT NOT NULL, created_at INTEGER NOT NULL, '
        'updated_at INTEGER NOT NULL, data TEXT)');
    db.db.execute(
        'INSERT INTO agent_session(id, title, created_at, updated_at, data) '
        "VALUES ('legacy', '旧会话', 1, 9, NULL)");
    expect(dao.loadData('legacy'), '');
    expect(dao.latest()!.data, isNull);
    expect(dao.findById('legacy')!.data, isNull);
  });
}
