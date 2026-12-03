/// 事前合并层 DAO（B9，schema v10）。
///
/// P0 dedup_stage1/stage2.json 的端侧持久化形态：
/// - stage1（'s1'）：dHash≤8 像素级组 → vectorize 消费（成员拷代表向量）；
/// - stage2（'s2'）：cos≥0.95 语义组 ∪ stage1 → ocr/ocrvec 消费
///   （成员拷代表 OcrRow / 文本块向量）。
/// 每轮全量重算 replace（内容 sha/dhash/向量变化后旧组自然失效）。
library;

import 'package:sqlite3/sqlite3.dart';

class MergeGroup {
  const MergeGroup({
    required this.memberId,
    required this.keepId,
    required this.stage,
  });

  final String memberId;
  final String keepId;
  final String stage;
}

class DedupMergeDao {
  DedupMergeDao(this.db);

  final Database db;

  static const String _cols = 'member_id, keep_id, stage';

  /// 全量替换所有 stage 映射（事务）。
  ///
  /// **语义**：清空全表（s1+s2）后插入 [rows]。设计意图：
  /// - s2 落库时已并入 s1 映射，与 s1 行同成员会冲突 → INSERT OR REPLACE
  /// - s1 落库前清 s2 旧行：s1 重算意味着像素组变化，
  ///   s2（依赖向量）必须跟着重算，旧行保留会造陈旧 skip
  /// - 调用方须确保 [rows] 包含目标 stage 的完整映射（stage 取自行 r.stage）
  ///
  /// #159：写入前检测循环依赖（A→B→C→A），防止下游遍历无限循环。
  void replaceAll(List<MergeGroup> rows) {
    // #159：循环依赖检测——沿 member→keep 链追踪，若回到已访问节点即环。
    final skipMap = <String, String>{for (final r in rows) r.memberId: r.keepId};
    for (final r in rows) {
      var current = r.memberId;
      final visited = <String>{};
      while (skipMap.containsKey(current)) {
        if (!visited.add(current)) {
          throw StateError('dedup_merge 循环依赖：$current 出现在环中');
        }
        current = skipMap[current]!;
      }
    }
    db.execute('BEGIN');
    try {
      db.execute('DELETE FROM dedup_merge');
      for (final r in rows) {
        db.execute(
          'INSERT OR REPLACE INTO dedup_merge ($_cols, created_at) VALUES (?, ?, ?, ?)',
          [r.memberId, r.keepId, r.stage, DateTime.now().millisecondsSinceEpoch],
        );
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// member → keep 映射（两个 stage 合并后的视图；s2 生成时已并入 s1）。
  /// 只返回代表图仍存活的映射：删代表图后折叠成员必须重新可见（S2）。
  /// 反查 loadGroupsByKeep 不改语义——去重页仍按同一张表展示。
  Map<String, String> loadSkipMap() => {
        for (final r in db.select('SELECT $_cols FROM dedup_merge '
            'WHERE keep_id IN (SELECT id FROM photo_meta WHERE deleted = 0)'))
          r['member_id'] as String: r['keep_id'] as String,
      };

  /// 仅 stage1 的映射（vectorize 消费口径）。
  Map<String, String> loadSkipMapStage1() => {
        for (final r in db.select('SELECT $_cols FROM dedup_merge '
            "WHERE stage = 's1' AND "
            'keep_id IN (SELECT id FROM photo_meta WHERE deleted = 0)'))
          r['member_id'] as String: r['keep_id'] as String,
      };

  /// keep → members 反查（消费方拷贝时按代表聚合）。
  Map<String, List<String>> loadGroupsByKeep() {
    final out = <String, List<String>>{};
    for (final r in db.select('SELECT $_cols FROM dedup_merge')) {
      out.putIfAbsent(r['keep_id'] as String, () => []).add(r['member_id'] as String);
    }
    return out;
  }

  /// 某 stage 行数（观测/调试）。
  int count({String? stage}) => stage == null
      ? db.select('SELECT COUNT(*) c FROM dedup_merge').first['c'] as int
      : db.select(
              'SELECT COUNT(*) c FROM dedup_merge WHERE stage = ?', [stage])
          .first['c'] as int;
}
