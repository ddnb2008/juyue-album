/// OCR 文本块向量 DAO（S4b，schema v5；v18 起双表：doubao 旧表 +
/// text-embedding-v3 新表，检索 v18 消费 v3 表）。
library;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

class TextBlockVecDao {
  TextBlockVecDao(this.db);

  final Database db;

  /// v18 起单表（v2 doubao 旧表 'text_block_vec' 已退役，检索 v18 消费 v3 表）。
  static const String table = 'text_block_vec3';

  void upsertBlock(String blockId, String photoId, Float32List vec) {
    db.execute(
      'INSERT OR REPLACE INTO $table(block_id, photo_id, vec, dim, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        blockId,
        photoId,
        vec.buffer.asUint8List(vec.offsetInBytes, vec.lengthInBytes),
        vec.length,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  Set<String> doneBlockIds() => {
        for (final r in db.select('SELECT block_id FROM $table'))
          r['block_id'] as String,
      };

  int countBlocks() =>
      db.select('SELECT COUNT(*) c FROM $table').first['c'] as int;

  /// 全量载入（检索用）：block_id → (photo_id, vec)。
  /// 损坏 blob（长度/维度不符）跳过该行 + 日志，不抛异常不中断查询。
  Map<String, (String, Float32List)> loadAll() {
    final out = <String, (String, Float32List)>{};
    for (final r in db.select(
        'SELECT block_id, photo_id, vec, dim FROM $table')) {
      final blockId = r['block_id'] as String;
      final vec = _decode(r['vec'], r['dim'] as int, blockId);
      if (vec == null) continue;
      out[blockId] = (r['photo_id'] as String, vec);
    }
    return out;
  }

  /// 返回 null=该行损坏（调用方跳过）。长度/维度不符或非法 float 均判损坏。
  static Float32List? _decode(Object blob, int dim, String blockId) {
    final b = blob as Uint8List;
    if (dim <= 0 || b.length != dim * 4) {
      debugPrint('[album-tbv] skip corrupt blob block=$blockId '
          'len=${b.length} dim=$dim（期望 ${dim * 4}）');
      return null;
    }
    try {
      final f = Float32List.view(b.buffer, b.offsetInBytes, dim);
      return Float32List.fromList(f);
    } catch (e) {
      debugPrint('[album-tbv] skip corrupt blob block=$blockId: $e');
      return null;
    }
  }
}
