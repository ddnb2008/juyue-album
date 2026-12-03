/// 全量 derive（架构契约 v18，2026-09-23）：media_source / text_dominant /
/// modality 三字段，输入全是持久事实（目录/文件名/EXIF 来源/OCR 表），
/// 不依赖前轮输出——天然幂等（旧级联仲裁对自身输出幂等是脆弱前提，
/// 已取代）；每轮管线调用，规则变化无需迁移。
library;

import '../../core/db/app_database.dart';
import '../../domain/photo_meta.dart';
import 'modality_heuristics.dart'
    show judgeMediaSource, textDominantOf, deriveModality;

/// 返回 modality 改判张数（新字段首次 derive 也算改判——旧值是粗回填）。
int recomputeModalityAll(AppDatabase db) {
  final ocrOf = {for (final o in db.ocrMeta.listAll()) o.photoId: o};
  final metas = db.photoMeta.listAll(); // BEGIN 前读完快照
  var changed = 0;
  // 单事务（2026-09-29 审计批）：全量 derive 最多数百条单行 UPDATE，
  // 逐条自动提交慢且中途失败留半截态；异常整体回滚（幂等，重跑即恢复）。
  db.db.execute('BEGIN');
  try {
    for (final m in metas) {
      final source = judgeMediaSource(
        dirName: m.dirName,
        fileName: m.fileName,
        hasExifTime: m.timeSource == TimeSource.exif,
      );
      final o = ocrOf[m.id];
      final td = textDominantOf(
        ocrDensity: o?.density ?? 0.0,
        nBlocks: o?.nBlocks ?? 0,
      );
      final modality = deriveModality(source: source, textDominant: td);
      if (source != m.mediaSource ||
          td != m.textDominant ||
          modality != m.modality) {
        // upsert 的 ON CONFLICT 已不更新 derive 字段（重扫保护），
        // 精修必须走 updateDerive 专用写路径。
        db.photoMeta.updateDerive(
          id: m.id,
          modality: modality,
          mediaSource: source,
          textDominant: td,
        );
        changed++;
      }
    }
    db.db.execute('COMMIT');
  } catch (_) {
    db.db.execute('ROLLBACK');
    rethrow;
  }
  return changed;
}
