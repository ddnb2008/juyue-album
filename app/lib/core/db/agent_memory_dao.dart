/// agent 记忆存储（v1：仅 ignored-proposal）。
library;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

class AgentMemoryDao {
  AgentMemoryDao(this.db);
  final Database db;

  void upsert(String key, String value, {int? updatedAt}) {
    final ts = updatedAt ?? DateTime.now().millisecondsSinceEpoch;
    db.execute(
        'INSERT OR REPLACE INTO agent_memory(key, value, updated_at) '
        'VALUES (?, ?, ?)',
        [key, value, ts]);
  }

  String? get(String key) {
    final rows = db.select('SELECT value FROM agent_memory WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  void delete(String key) {
    db.execute('DELETE FROM agent_memory WHERE key = ?', [key]);
  }

  /// 取 updated_at 在 [since, now] 范围内的行（注入用）。
  List<(String, String)> listSince(int sinceEpochMs) => [
        for (final r in db.select(
            'SELECT key, value FROM agent_memory '
            'WHERE updated_at >= ? '
            'ORDER BY updated_at DESC',
            [sinceEpochMs]))
          (r['key'] as String, r['value'] as String),
      ];

  /// 按前缀计数（测试用）。
  @visibleForTesting
  int countLike(String prefix) {
    final rows = db.select(
        'SELECT COUNT(*) AS c FROM agent_memory WHERE key LIKE ?',
        ['$prefix%']);
    return rows.first['c'] as int;
  }
}