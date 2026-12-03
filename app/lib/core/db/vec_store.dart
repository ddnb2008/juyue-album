import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../core/config/app_config.dart';

/// 向量命中（检索结果）。
class VecHit {
  const VecHit({required this.photoId, required this.score});

  final String photoId;
  final double score; // 余弦相似度 [-1, 1]
}

/// 向量表 DAO + 内存暴力余弦检索（S2.2）。
///
/// 现役只服务 `visual_vec` 表（生产唯一构造点在 app_database.dart）；
/// `text_vec` 表已于 schema v36（commit 14c74fa）退役。
///
/// 存储：BLOB = float32 小端（2048×4 字节）；dim/model 冗余记录便于
/// 换模型时全量重建判断。MVP 规模（<2 万）内存全量暴力余弦（<10ms），不上 ANN。
class VecStore {
  VecStore(this._db, {this.table = 'visual_vec'});

  final Database _db;

  /// 'visual_vec'（现役唯一生产表；'text_vec' 已随 schema v36 退役）。
  final String table;

  /// 单行 upsert（向量即内容：同 photo_id 覆盖）。
  void upsert(String photoId, Float32List vec, {String? model}) {
    _db.execute(
      'INSERT INTO $table (photo_id, vec, dim, model, created_at) '
      'VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(photo_id) DO UPDATE SET '
      'vec=excluded.vec, dim=excluded.dim, model=excluded.model',
      [
        photoId,
        encodeFloat32(vec),
        vec.length,
        model ?? AppConfig.embeddingModel,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// 批量事务 upsert。
  ///
  /// 批量大小 [_kUpsertBatchSize] 基于 SQLite 默认日志限制（~40MB）
  /// 与典型向量维度（1024 维 × 4B = 4KB/条）。500 条 ≈ 2MB，
  /// 留余量供事务日志与索引更新，避免超限。
  static const int _kUpsertBatchSize = 500;

  void upsertAll(Iterable<({String photoId, Float32List vec})> rows) {
    final batch = <({String photoId, Float32List vec})>[];
    for (final r in rows) {
      batch.add(r);
      if (batch.length >= _kUpsertBatchSize) {
        _upsertBatch(batch);
        batch.clear();
      }
    }
    if (batch.isNotEmpty) _upsertBatch(batch);
  }

  void _upsertBatch(List<({String photoId, Float32List vec})> rows) {
    _db.execute('BEGIN');
    try {
      for (final r in rows) {
        upsert(r.photoId, r.vec);
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 断点续跑游标：已有向量的 photo_id 集合。
  Set<String> donePhotoIds() => _db
      .select('SELECT photo_id FROM $table')
      .map((r) => r['photo_id'] as String)
      .toSet();

  /// 单张向量存在判定（O(1) 索引查找，替代全表扫描）。
  bool hasPhotoId(String photoId) {
    final rows = _db.select(
      'SELECT 1 FROM $table WHERE photo_id = ?',
      [photoId],
    );
    return rows.isNotEmpty;
  }

  int count() =>
      _db.select('SELECT COUNT(*) c FROM $table').first['c'] as int;

  Float32List? get(String photoId) {
    final rows = _db.select(
      'SELECT vec, dim FROM $table WHERE photo_id = ?',
      [photoId],
    );
    if (rows.isEmpty) return null;
    return decodeFloat32(rows.first['vec'], rows.first['dim'] as int);
  }

  /// 全量载入内存（检索用；MVP 万级规模一次 <100ms）。
  Map<String, Float32List> loadAll() => {
        for (final r in _db.select('SELECT photo_id, vec, dim FROM $table'))
          r['photo_id'] as String: decodeFloat32(r['vec'], r['dim'] as int),
      };

  /// 仅加载 photo_id 集合（不加载向量；enrich 启动计数用）。
  Set<String> loadIds() => _db
      .select('SELECT photo_id FROM $table')
      .map((r) => r['photo_id'] as String)
      .toSet();

  /// 暴力余弦 top-K（全库扫描，S3 召回入口）。
  List<VecHit> topK(Float32List query, int k,
      {Map<String, Float32List>? corpus}) {
    final pool = corpus ?? loadAll();
    final q = _normalize(query);
    final hits = <VecHit>[];
    var skipped = 0;
    for (final e in pool.entries) {
      var dot = 0.0;
      var norm2 = 0.0;
      final v = e.value;
      // 跨维防崩：异空间向量无意义，跳过。
      if (v.length != q.length) {
        skipped++;
        continue;
      }
      for (var i = 0; i < v.length; i++) {
        dot += q[i] * v[i];
        norm2 += v[i] * v[i];
      }
      final cos = norm2 > 0 ? dot / math.sqrt(norm2) : 0.0;
      hits.add(VecHit(photoId: e.key, score: cos));
    }
    if (skipped > 0) {
      debugPrint('[vec-store] topK skipped $skipped $table rows: dim != ${query.length}');
    }
    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.take(k).toList();
  }

  Float32List _normalize(Float32List v) {
    var norm = 0.0;
    for (var i = 0; i < v.length; i++) {
      norm += v[i] * v[i];
    }
    norm = math.sqrt(norm);
    final out = Float32List(v.length);
    if (norm == 0) return out;
    for (var i = 0; i < v.length; i++) {
      out[i] = v[i] / norm;
    }
    return out;
  }

  /// Float32List → BLOB（float32 原始缓冲直读，little-endian）。
  /// 同字节序 DAO（face_dao 等）共用。
  static Uint8List encodeFloat32(Float32List v) =>
      v.buffer.asUint8List(v.offsetInBytes, v.lengthInBytes);

  /// BLOB → Float32List（视图还原；blob 字长必须 = dim×4）。
  static Float32List decodeFloat32(Object blob, int dim) {
    // sqlite3 dart 返回 Uint8List（BLOB 列）。
    final bytes = blob as Uint8List;
    // 防御：长度必须是 4 的倍数且与 dim 一致。
    if (bytes.length != dim * 4) {
      throw StateError('vec blob corrupt: \${bytes.length} != \${dim * 4}');
    }
    return Float32List.view(bytes.buffer, bytes.offsetInBytes, dim);
  }
}
