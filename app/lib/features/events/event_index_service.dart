/// S5/B3 事件级检索索引（P0 m2_event_search 口径）。
///
/// 三级条目：L1 旅行（模板文本，最强召回单元）/ L2 多张事件（旅行已
/// 吸收的跳过）/ L3 簇兜底（仅当该簇无多张事件）。检索：query 文本
/// 向量同空间余弦 + TRAVEL_BOOST 0.06 结构先验，top-k 免 rerank。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../data/embedding/embedding_client.dart';

class IndexEntry {
  const IndexEntry({
    required this.key,
    required this.type,
    required this.name,
    required this.text,
    required this.nPhotos,
    this.startMs,
    this.endMs,
    required this.vec,
  });

  final String key;
  final String type; // travel | event | cluster
  final String name;
  final String text;
  final int nPhotos;
  final int? startMs;
  final int? endMs;
  final Float32List vec;
}

class EventIndexHit {
  const EventIndexHit({
    required this.cos,
    required this.type,
    required this.name,
    required this.nPhotos,
  });

  final double cos;
  final String type;
  final String name;
  final int nPhotos;
}

class EventIndexService {
  EventIndexService(this.db, this.embedder);

  final AppDatabase db;
  final EmbeddingClient embedder;

  static const double travelBoost = 0.06;

  static String d10(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String().substring(0, 10);

  /// 重建索引（内容 hash 失效则全量重建）。返回条目数。
  /// [onProgress] 每批嵌入后回调（T6 段内进度；缓存命中时不回调）。
  Future<int> rebuild({void Function(int done, int total)? onProgress}) async {
    final travels = db.eventDao.listTravels();
    final events = db.eventDao.listEvents();
    final clusters = db.clusterDao.listAll();
    final usedEkeys = <String>{};
    for (final t in travels) {
      usedEkeys.addAll(t.memberKeys.split(','));
    }
    final nameOf = <String, String>{};
    for (final e in events) {
      final nm = e.name;
      if (nm != null && nm.isNotEmpty) nameOf[e.clusterId] = nm;
    }

    final rows = <List<Object?>>[]; // [key, type, name, text, n, start, end]
    // L1 旅行。
    for (final t in travels) {
      final memberNames = t.memberKeys.split(',').take(8).map((k) {
        final e = events.where((x) => x.eventKey == k).firstOrNull;
        return e?.name ?? nameOf[e?.clusterId ?? ''] ?? k;
      }).join('、');
      final text = '一次外出旅行旅游渡假出去玩的照片合集: ${t.name}。'
          '${d10(t.startMs)} 至 ${d10(t.endMs)}, 共 ${t.n} 张照片, '
          '包括 $memberNames。这类照片是旅行旅游度假出行游玩时拍的';
      rows.add(['travel_${d10(t.startMs)}_${t.name.substring(0, t.name.length.clamp(0, 12))}',
          'travel', t.name, text, t.n, t.startMs, t.endMs]);
    }
    // L2 多张事件（旅行已吸收的跳过）。
    final subsWithEvent = <String>{};
    for (final e in events) {
      if (!usedEkeys.contains(e.eventKey) && e.n >= 2) subsWithEvent.add(e.clusterId);
    }
    for (final e in events) {
      if (usedEkeys.contains(e.eventKey) || e.n < 2) continue;
      final nm = e.name ?? nameOf[e.clusterId] ?? e.clusterId;
      final text = '$nm, ${d10(e.startMs)} 拍摄的 ${e.n} 张照片';
      rows.add([e.eventKey, 'event', '$nm(${d10(e.startMs)})', text, e.n, e.startMs, e.endMs]);
    }
    // L3 簇兜底（该簇无多张事件时）。
    for (final c in clusters) {
      final nm = c.name;
      if (nm == null || nm.isEmpty) continue;
      if (subsWithEvent.contains(c.clusterId)) continue;
      rows.add([c.clusterId, 'cluster', nm, '$nm 主题的照片合集', c.size, null, null]);
    }

    // 内容 hash：key+text 序列 + 向量模型（P0 口径 + 2026-09-17 换模型
    // 强制重建——旧豆包向量对新 WeMM query 是跨空间检索，必坏）。
    final idxHash = Object.hashAll([
      AppConfig.embeddingModel,
      for (final r in rows) Object.hash(r[0], r[3]),
    ]).toString();
    final cur = db.db
        .select('SELECT COUNT(*) c, MAX(idx_hash) h FROM event_index')
        .first;
    final nCached = cur['c'] as int;
    final hCached = cur['h'] as String?;
    if (nCached == rows.length && hCached == idxHash) {
      debugPrint('[album-evtidx] 命中缓存 $nCached 条');
      return nCached;
    }
    // 全量重建（批量嵌入，2026-09-19：批量 16/调用——67 条从逐条串行
    // ~1-3 分钟降至数秒；MaaS 原生支持多条目单调用）。
    // 原子性（2026-09-29 审计批）：先全部嵌入进内存，再单事务
    // DELETE+INSERT——此前 DELETE 与 INSERT 之间裸夹网络 I/O，中途
    // 失败会清空索引不补。现在失败则旧索引保留，下次管线/重命名重试。
    final vecs = <Float32List>[];
    const chunkN = 16;
    for (var s = 0; s < rows.length; s += chunkN) {
      final chunk = rows.sublist(s, math.min(s + chunkN, rows.length));
      vecs.addAll(await embedder
          .embedTextBatch([for (final r in chunk) r[3] as String]));
      final done = math.min(s + chunkN, rows.length);
      debugPrint('[album-evtidx] embed $done/${rows.length}');
      onProgress?.call(done, rows.length);
    }
    db.db.execute('BEGIN');
    try {
      db.db.execute('DELETE FROM event_index');
      final ins = db.db.prepare(
          'INSERT INTO event_index(key, type, name, text, n_photos, start_t, end_t, vec, idx_hash) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)');
      try {
        for (var i = 0; i < rows.length; i++) {
          final r = rows[i];
          final v = vecs[i];
          ins.execute([
            r[0], r[1], r[2], r[3], r[4], r[5], r[6],
            v.buffer.asUint8List(v.offsetInBytes, v.lengthInBytes),
            idxHash,
          ]);
        }
      } finally {
        ins.close();
      }
      db.db.execute('COMMIT');
    } catch (_) {
      db.db.execute('ROLLBACK');
      rethrow;
    }
    debugPrint('[album-evtidx] 重建 ${rows.length} 条');
    return rows.length;
  }

  List<EventIndexHit> search(Float32List queryVec, {int topK = 5}) {
    var qn = 0.0;
    for (var i = 0; i < queryVec.length; i++) {
      qn += queryVec[i] * queryVec[i];
    }
    qn = math.sqrt(qn);
    final rows = db.db
        .select('SELECT key, type, name, n_photos, vec FROM event_index');
    final scored = <EventIndexHit>[];
    for (final r in rows) {
      final b = r['vec'] as Uint8List;
      final v = Float32List.view(b.buffer, b.offsetInBytes, b.lengthInBytes ~/ 4);
      var s = 0.0;
      for (var i = 0; i < v.length && i < queryVec.length; i++) {
        s += v[i] * queryVec[i];
      }
      var cos = qn == 0 ? 0.0 : s / qn; // 库内向量已归一（embed 返回归一后）
      if (r['type'] == 'travel') cos += travelBoost;
      scored.add(EventIndexHit(
          cos: cos, type: r['type'] as String,
          name: r['name'] as String, nPhotos: r['n_photos'] as int));
    }
    scored.sort((a, b) => b.cos.compareTo(a.cos));
    return scored.take(topK).toList();
  }
}
