/// OCR 全文向量 DAO（2026-09-12 enrich 模式）。
///
/// 存储 OCR 全文单条 1024 维向量（2026-09-27 起 qwen3.7-text-embedding
/// 标准版对 text[:1500] 的 embedding；来源 enrich 服务返回 + 端侧
/// backfillOcrFullVecs 补嵌）。与 text_block_vec3（分块向量）并存：
/// - text_block_vec3：检索召回用（legacy ocrvec 阶段本地组块+embed）
/// - ocr_full_vec：doc 域聚类（载体路由 DOC 域）消费
///
/// 断点续跑：donePhotoIds() 返回已存 photo_id。
library;

import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

class OcrFullVecDao {
  OcrFullVecDao(this.db, {this.expectedDim = 1024});

  final Database db;

  /// 向量维度（云档=1024 qwen3.7-text-embedding；本地档=768 EmbeddingGemma）。
  /// 默认 1024 零回归（既有云库构造点不变）。
  final int expectedDim;

  void upsert(String photoId, Float32List vec) {
    // sqlite3 dart 绑定不接受 Float32List 直接当 BLOB，转 Uint8List
    final blob = vec.buffer.asUint8List(vec.offsetInBytes, vec.lengthInBytes);
    db.execute(
      'INSERT OR REPLACE INTO ocr_full_vec(photo_id, vec, created_at) '
      'VALUES (?, ?, ?)',
      [photoId, blob, DateTime.now().millisecondsSinceEpoch],
    );
  }

  Float32List? load(String photoId) {
    final r = db.select(
      'SELECT vec FROM ocr_full_vec WHERE photo_id = ?', [photoId]);
    if (r.isEmpty) return null;
    return _decode(r.first['vec'] as Uint8List);
  }

  /// 全量载入（2026-09-18 文档文本细分用）。
  Map<String, Float32List> loadAll() => {
        for (final r in db.select('SELECT photo_id, vec FROM ocr_full_vec'))
          r['photo_id'] as String: _decode(r['vec'] as Uint8List),
      };

  Float32List _decode(Uint8List bytes) {
    if (bytes.length != expectedDim * 4) {
      throw StateError(
          'ocr_full_vec blob corrupt: ${bytes.length} != ${expectedDim * 4}');
    }
    return Float32List.view(bytes.buffer, bytes.offsetInBytes, expectedDim);
  }

  Set<String> donePhotoIds() {
    final r = db.select('SELECT photo_id FROM ocr_full_vec');
    return {for (final row in r) row['photo_id'] as String};
  }

  int count() {
    final r = db.select('SELECT COUNT(*) AS n FROM ocr_full_vec');
    return r.first['n'] as int;
  }
}
