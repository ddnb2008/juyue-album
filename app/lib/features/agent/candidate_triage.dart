/// Viewgate v4 候选分诊（纯函数+三表批量查询，2026-11-17）。
///
/// HIGH=需检视（文档/文字密集）；LOW=视觉类且短 OCR 已完成，可按类目跳过；
/// UNKNOWN=其余。LOW 优先判定，文档 modality 误标不得把视觉短 OCR 拉回 HIGH。
/// carrier / modality 单独不得把视觉类判 LOW，也不得单独构成 HIGH（后者
/// 仅 modality=='document' 参与）。
library;

import '../../core/db/app_database.dart';
import '../../domain/tag_taxonomy.dart' show kMainTagNames;

enum CandidateClass { high, low, unknown }

class CandidateTriage {
  const CandidateTriage({
    required this.photoId,
    required this.category,
    required this.klass,
    required this.modality,
    required this.carrier,
    required this.ocrLen,
    required this.textDominant,
  });

  final String photoId;

  /// kMainTagNames 八类中文名（未知/越界索引落「其他」）。
  final String category;
  final CandidateClass klass;
  final String modality;
  final String carrier;
  final int ocrLen;
  final int textDominant;
}

/// 三表各一次 IN 查询（≤200 id，分块避免撞 SQLite 999 绑定上限）。
Map<String, CandidateTriage> triageCandidates(
  AppDatabase db,
  Iterable<String> photoIds, {
  List<String>? queryLog,
}) {
  final ids = photoIds.toSet().toList();
  if (ids.isEmpty) return const {};

  final metas = <String, ({String modality, String carrier, int textDominant})>{};
  final tags = <String, int>{};
  final ocrs = <String, ({String status, int len})>{};

  for (var i = 0; i < ids.length; i += 400) {
    final chunk = ids.sublist(i, (i + 400).clamp(0, ids.length));
    final marks = List.filled(chunk.length, '?').join(',');
    queryLog?.add('photo_meta');
    for (final r in db.db.select(
        'SELECT id, modality, carrier, text_dominant FROM photo_meta WHERE id IN ($marks)',
        chunk)) {
      metas[r['id'] as String] = (
        modality: (r['modality'] as String?) ?? '',
        carrier: (r['carrier'] as String?) ?? '',
        textDominant: (r['text_dominant'] as int?) ?? 0,
      );
    }
    queryLog?.add('photo_tag');
    for (final r in db.db.select(
        'SELECT photo_id, main_tag FROM photo_tag WHERE photo_id IN ($marks)',
        chunk)) {
      tags[r['photo_id'] as String] = (r['main_tag'] as int?) ?? 7;
    }
    queryLog?.add('ocr_meta');
    for (final r in db.db.select(
        'SELECT photo_id, status, length(trim(text)) AS ocr_len '
        'FROM ocr_meta WHERE photo_id IN ($marks)',
        chunk)) {
      ocrs[r['photo_id'] as String] = (
        status: (r['status'] as String?) ?? '',
        len: (r['ocr_len'] as int?) ?? 0,
      );
    }
  }

  return {
    for (final id in ids)
      id: triageOne(id, metas[id], tags[id], ocrs[id]),
  };
}

/// 单条分诊（供纯逻辑测试直接调用；批量路径逐条转发本函数）。
CandidateTriage triageOne(
  String id,
  ({String modality, String carrier, int textDominant})? meta,
  int? mainTag,
  ({String status, int len})? ocr,
) {
  final modality = meta?.modality ?? '';
  final carrier = meta?.carrier ?? '';
  final td = meta?.textDominant ?? 0;
  final tagIndex = mainTag ?? 7;
  final category = tagIndex >= 0 && tagIndex < kMainTagNames.length
      ? kMainTagNames[tagIndex]
      : kMainTagNames[kMainTagNames.length - 1];
  final ocrLen = ocr?.len ?? 0;
  final status = ocr?.status ?? '';

  // LOW 先行：视觉类 + 已完成短 OCR。modality 误标 document 不夺 LOW。
  final low = (tagIndex >= 2 && tagIndex <= 6) &&
      ocr != null &&
      (status == 'done' || status == 'imported') &&
      ocrLen <= 30;
  final high = !low &&
      (carrier == 'doc' ||
          modality == 'document' ||
          tagIndex == 1 ||
          (td == 1 && ocrLen >= 60));
  final klass = low
      ? CandidateClass.low
      : high
          ? CandidateClass.high
          : CandidateClass.unknown;
  return CandidateTriage(
    photoId: id,
    category: category,
    klass: klass,
    modality: modality,
    carrier: carrier,
    ocrLen: ocrLen,
    textDominant: td,
  );
}
