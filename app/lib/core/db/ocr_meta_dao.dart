/// OCR 结果 DAO（S4a，schema v4）。
///
/// 断点续跑口径：doneIds = status='done' 或 'imported' 的 photo_id
/// （pending_long_image / failed 重跑时重试）。
library;

import 'package:sqlite3/sqlite3.dart';

class OcrRow {
  const OcrRow({
    required this.photoId,
    required this.text,
    required this.density,
    required this.nBlocks,
    required this.status,
    required this.source,
  });

  final String photoId;
  final String text;
  final double density;
  final int nBlocks;
  final String status;
  final String source;

  bool get hasText => text.trim().isNotEmpty && nBlocks > 0;
}

class OcrMetaDao {
  OcrMetaDao(this.db);

  final Database db;

  void upsert(OcrRow r) {
    db.execute(
      'INSERT OR REPLACE INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        r.photoId,
        r.text,
        r.density,
        r.nBlocks,
        r.status,
        r.source,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  OcrRow? get(String photoId) {
    final rows = db.select(
      'SELECT photo_id, text, density, n_blocks, status, source FROM ocr_meta WHERE photo_id = ?',
      [photoId],
    );
    if (rows.isEmpty) return null;
    return _fromRow(rows.first);
  }

  /// 已完成集合（断点续跑跳过口径）。
  Set<String> donePhotoIds() => {
        for (final r in db.select(
            "SELECT photo_id FROM ocr_meta WHERE status IN ('done','imported')"))
          r['photo_id'] as String,
      };

  /// 单张已完成判定（O(1) 索引查找，替代全表扫描）。
  bool hasDone(String photoId) {
    final rows = db.select(
      "SELECT 1 FROM ocr_meta WHERE photo_id = ? AND status IN ('done','imported')",
      [photoId],
    );
    return rows.isNotEmpty;
  }

  int count({String? status}) => status == null
      ? db.select('SELECT COUNT(*) c FROM ocr_meta').first['c'] as int
      : db.select('SELECT COUNT(*) c FROM ocr_meta WHERE status = ?', [status])
          .first['c'] as int;

  int countHasText() => db.select(
          "SELECT COUNT(*) c FROM ocr_meta WHERE TRIM(text) != '' AND n_blocks > 0")
      .first['c'] as int;

  /// 含文图列表（S4b 文本向量用）。
  List<OcrRow> listHasText() => db
      .select("SELECT photo_id, text, density, n_blocks, status, source "
          "FROM ocr_meta WHERE TRIM(text) != '' AND n_blocks > 0")
      .map(_fromRow)
      .toList();

  /// 全量列表（命名服务用）。
  List<OcrRow> listAll() => db
      .select("SELECT photo_id, text, density, n_blocks, status, source "
          "FROM ocr_meta")
      .map(_fromRow)
      .toList();

  OcrRow _fromRow(Row row) => OcrRow(
        photoId: row['photo_id'] as String,
        text: (row['text'] ?? '') as String,
        density: (row['density'] as num?)?.toDouble() ?? 0,
        nBlocks: (row['n_blocks'] as int?) ?? 0,
        status: (row['status'] ?? 'done') as String,
        source: (row['source'] ?? 'mlkit') as String,
      );
}
