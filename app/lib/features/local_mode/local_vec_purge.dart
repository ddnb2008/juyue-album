import '../../core/db/app_database.dart';

/// 清除本地库 visual_vec 中维度 != [keepDim] 的行（异空间向量,跨空间余弦无意义）。
/// 返回删除行数。本地档 egg 视觉恒 768。
int purgeForeignVisualVecs(AppDatabase db, {int keepDim = 768}) {
  // sqlite3 Dart API 同步且 execute 返回 void → 先 count 再 delete
  final countBefore = db.db.select(
    'SELECT COUNT(*) c FROM visual_vec WHERE dim != ?',
    [keepDim],
  ).first['c'] as int;

  if (countBefore == 0) return 0;

  db.db.execute('DELETE FROM visual_vec WHERE dim != ?', [keepDim]);
  return countBefore;
}