/// agent 会话存储（M6 批次五 spec 拍板①③）：每会话一行，data 列存
/// entries+history 整体 JSON。30MB 总量硬边界：save 前 evictOverCap
/// 最旧淘汰（活跃会话豁免）。总量 30MB（字节）上限 + 控制器侧单会话 300 条上限。
library;

import 'package:sqlite3/sqlite3.dart';

class AgentSessionRow {
  const AgentSessionRow({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.data,
  });
  final String id;
  final String title;
  final int createdAt;
  final int updatedAt;

  /// 会话 blob；listAll 不载（列表页零大字段），save/latest 载。
  final String? data;
}

class AgentSessionDao {
  AgentSessionDao(this.db);
  final Database db;

  void save(AgentSessionRow r) {
    // #117：data 是会话 blob 本体。listAll() 行不带 blob（data=null），
    // 直接 save 会经 INSERT OR REPLACE 把已存 JSON 覆成空串（重命名路径
    // 一旦漏 loadData 回填即整会话静默丢失）。生产两处调用点均带非空
    // data；null 一律显式拒绝，把契约陷阱变成即时错误。
    if (r.data == null) {
      throw ArgumentError(
          'save 要求 data 非空（listAll 行不带 blob，须先 loadData 回填）');
    }
    db.execute(
        'INSERT OR REPLACE INTO agent_session'
        '(id, title, created_at, updated_at, data) VALUES (?, ?, ?, ?, ?)',
        [r.id, r.title, r.createdAt, r.updatedAt, r.data]);
  }

  /// updated_at 倒序；data 不载。
  List<AgentSessionRow> listAll() => [
        for (final r in db.select(
            'SELECT id, title, created_at, updated_at FROM agent_session '
            'ORDER BY updated_at DESC'))
          AgentSessionRow(
              id: r['id'] as String,
              title: r['title'] as String,
              createdAt: r['created_at'] as int,
              updatedAt: r['updated_at'] as int),
      ];

  String? loadData(String id) {
    final rows = db.select(
        'SELECT data FROM agent_session WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    // #347：迁移库/空会话 data 列可能为 NULL，容错返空串而非 TypeError。
    return rows.first['data'] as String? ?? '';
  }

  /// updated_at 最大一行（含 data；启动恢复用）。空表 null。
  AgentSessionRow? latest() {
    final rows = db.select(
        'SELECT id, title, created_at, updated_at, data FROM agent_session '
        'ORDER BY updated_at DESC LIMIT 1');
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// 单行查询（主键索引 O(log n)）。
  AgentSessionRow? findById(String id) {
    final rows = db.select(
        'SELECT id, title, created_at, updated_at, data FROM agent_session WHERE id = ?',
        [id]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  AgentSessionRow _fromRow(Map<String, Object?> r) => AgentSessionRow(
      id: r['id'] as String,
      title: r['title'] as String,
      createdAt: r['created_at'] as int,
      updatedAt: r['updated_at'] as int,
      // #347：data 列可能为 NULL（迁移库/空会话），容错返 null 而非 TypeError。
      data: r['data'] as String?);

  void delete(String id) =>
      db.execute('DELETE FROM agent_session WHERE id = ?', [id]);

  /// 30MB 硬边界（拍板③）：SUM(LENGTH(CAST(data AS BLOB)))（字节，M7）超 capBytes 时按
  /// updated_at 最旧删除（keepId 豁免），返回淘汰行数；未触发返回 0。
  /// 不删 keepId 即使只剩它超限（写路径活跃会话永不丢）。
  int evictOverCap(int capBytes, String keepId) {
    final total =
        db.select(
            'SELECT COALESCE(SUM(LENGTH(CAST(data AS BLOB))),0) t FROM agent_session')
                .first['t'] as int;
    if (total <= capBytes) return 0;
    var evicted = 0;
    db.execute('BEGIN'); // #28 事务保护
    try {
      final victims = db.select(
          'SELECT id, COALESCE(LENGTH(CAST(data AS BLOB)),0) len FROM agent_session '
          'WHERE id != ? ORDER BY updated_at ASC',
          [keepId]);
      var acc = total;
      for (final v in victims) {
        if (acc <= capBytes) break;
        db.execute('DELETE FROM agent_session WHERE id = ?', [v['id']]);
        acc -= v['len'] as int;
        evicted++;
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    return evicted;
  }
}
