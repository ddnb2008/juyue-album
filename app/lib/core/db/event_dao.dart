/// 事件/旅行 DAO（S5，schema v7）。
library;

import 'package:sqlite3/sqlite3.dart';

class EventRow {
  const EventRow({
    required this.eventKey,
    required this.clusterId,
    this.name,
    required this.category,
    required this.n,
    required this.startMs,
    required this.endMs,
    required this.spanHours,
    this.nameSrc = 'fallback',
  });

  final String eventKey;
  final String clusterId;
  final String? name;
  final String category;
  final int n;
  final int startMs;
  final int endMs;
  final double spanHours;

  /// 'fallback'（三级兜底命名）| 'vlm'（V7 看图命名）。
  final String nameSrc;
}

class TravelRow {
  const TravelRow({
    required this.travelId,
    required this.name,
    required this.n,
    required this.startMs,
    required this.endMs,
    required this.memberKeys,
  });

  final String travelId;
  final String name;
  final int n;
  final int startMs;
  final int endMs;
  final String memberKeys;
}

class EventDao {
  EventDao(this.db);

  final Database db;

  void replaceAll(List<EventRow> events,
      List<(String, String, String)> photoAssign, List<TravelRow> travels) {
    db.execute('BEGIN');
    try {
      db.execute('DELETE FROM photo_event');
      db.execute('DELETE FROM event');
      db.execute('DELETE FROM travel');
      final se = db.prepare(
          'INSERT INTO event(event_key, cluster_id, name, category, n, start_t, end_t, span_h, name_src) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)');
      final sp = db.prepare(
          'INSERT OR REPLACE INTO photo_event(photo_id, event_key, time_src) VALUES (?, ?, ?)');
      final st = db.prepare(
          'INSERT INTO travel(travel_id, name, n, start_t, end_t, member_event_keys) '
          'VALUES (?, ?, ?, ?, ?, ?)');
      try {
        for (final e in events) {
          se.execute([
            e.eventKey, e.clusterId, e.name, e.category, e.n,
            e.startMs, e.endMs, e.spanHours, e.nameSrc,
          ]);
        }
        for (final (pid, ek, src) in photoAssign) {
          sp.execute([pid, ek, src]);
        }
        for (final t in travels) {
          st.execute([t.travelId, t.name, t.n, t.startMs, t.endMs, t.memberKeys]);
        }
      } finally {
        se.close();
        sp.close();
        st.close();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  List<EventRow> listEvents() => db
      .select('SELECT event_key, cluster_id, name, category, n, start_t, end_t, span_h, name_src '
          'FROM event ORDER BY start_t')
      .map((r) => EventRow(
            eventKey: r['event_key'] as String,
            clusterId: r['cluster_id'] as String,
            name: r['name'] as String?,
            category: r['category'] as String,
            n: r['n'] as int,
            startMs: r['start_t'] as int,
            endMs: r['end_t'] as int,
            spanHours: (r['span_h'] as num).toDouble(),
            nameSrc: r['name_src'] as String? ?? 'fallback',
          ))
      .toList();

  List<TravelRow> listTravels() => db
      .select('SELECT travel_id, name, n, start_t, end_t, member_event_keys '
          'FROM travel ORDER BY start_t')
      .map((r) => TravelRow(
            travelId: r['travel_id'] as String,
            name: r['name'] as String,
            n: r['n'] as int,
            startMs: r['start_t'] as int,
            endMs: r['end_t'] as int,
            memberKeys: r['member_event_keys'] as String,
          ))
      .toList();

  /// 事件 VLM 命名落库（2026-09-13 V7 事件重命名）。幂等 UPDATE，
  /// 只动 name/name_src 不碰其他列；失败调用方不写（保留旧名）。
  void updateName(String eventKey, String name) {
    db.execute(
        "UPDATE event SET name = ?, name_src = 'vlm' WHERE event_key = ?",
        [name, eventKey]);
  }

  int countEvents() => db.select('SELECT COUNT(*) c FROM event').first['c'] as int;
  int countTravels() =>
      db.select('SELECT COUNT(*) c FROM travel').first['c'] as int;

  // ---- agent 查询侧点查（A14③/T17：替代 photo_event 全表载入）----

  /// 某事件的全部成员照片 id（query_photos 事件过滤用）。
  Set<String> photoIdsOfEvent(String eventKey) => {
        for (final r in db.select(
            'SELECT photo_id FROM photo_event WHERE event_key = ?',
            [eventKey]))
          r['photo_id'] as String,
      };

  /// 指定照片集的事件 key 映射（get_photo_details ≤5 张点查用）。
  Map<String, String> eventKeyOf(List<String> photoIds) {
    if (photoIds.isEmpty) return const {};
    final pp = List.filled(photoIds.length, '?').join(', ');
    return {
      for (final r in db.select(
          'SELECT photo_id, event_key FROM photo_event WHERE photo_id IN ($pp)',
          photoIds))
        r['photo_id'] as String: r['event_key'] as String,
    };
  }

  /// 全部 VLM 命名事件（含成员集；rebuild 前快照，用于名继承）。
  List<VlmEventRecord> loadVlmEvents() {
    final rows = db
        .select("SELECT event_key, cluster_id, name FROM event "
            "WHERE name_src = 'vlm' AND name IS NOT NULL");
    if (rows.isEmpty) return const [];
    final membersOf = <String, Set<String>>{};
    for (final r in db.select('SELECT event_key, photo_id FROM photo_event')) {
      membersOf
          .putIfAbsent(r['event_key'] as String, () => {})
          .add(r['photo_id'] as String);
    }
    return [
      for (final r in rows)
        VlmEventRecord(
          eventKey: r['event_key'] as String,
          clusterId: r['cluster_id'] as String,
          name: r['name'] as String,
          members: membersOf[r['event_key'] as String] ?? const {},
        ),
    ];
  }

  /// VLM 名继承匹配（2026-09-16 修复，纯函数单测锚点）。
  ///
  /// 事件 rebuild 全删全插，event_key `{clusterId}_e{N}` 的 N 会因簇内
  /// 事件增删整体移位——按 key 匹配不可靠，成员集才是事件本体。规则：
  /// 每个旧 VLM 事件在**同簇**新事件中找成员交集最大者，交集 ≥ 旧成员
  /// 半数才继承（增员无碍；减员过半＝本体变化，回退三级兜底）；两个旧
  /// 事件并入同一新事件时取旧成员多者（更大的主体更可信）。
  static Map<String, String> inheritVlmNames({
    required List<VlmEventRecord> oldVlm,
    required List<(String, String, Set<String>)> newEvents,
  }) {
    final claimed = <String, VlmEventRecord>{};
    for (final old in oldVlm) {
      String? bestKey;
      var bestInter = 0;
      for (final (ek, cid, members) in newEvents) {
        if (cid != old.clusterId) continue;
        var inter = 0;
        for (final pid in old.members) {
          if (members.contains(pid)) inter++;
        }
        if (inter > bestInter) {
          bestInter = inter;
          bestKey = ek;
        }
      }
      if (bestKey == null || bestInter * 2 < old.members.length) continue;
      final cur = claimed[bestKey];
      if (cur == null || old.members.length > cur.members.length) {
        claimed[bestKey] = old;
      }
    }
    return {for (final e in claimed.entries) e.key: e.value.name};
  }
}

/// 旧 VLM 命名事件快照（loadVlmEvents 产物，inheritVlmNames 输入）。
class VlmEventRecord {
  const VlmEventRecord({
    required this.eventKey,
    required this.clusterId,
    required this.name,
    required this.members,
  });

  final String eventKey;
  final String clusterId;
  final String name;
  final Set<String> members;
}
