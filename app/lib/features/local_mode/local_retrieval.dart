import 'dart:typed_data';

import '../../core/db/vec_store.dart';
import '../../core/db/ocr_full_vec_dao.dart';
import '../search/search_service.dart';

/// Text embedding function type (768-dim L2-normalized output).
typedef TextEmbedFn = Future<Float32List> Function(String text);

/// 本地档检索 runner：查询文本→嵌入→双源 topK→加权融合→top-k。
///
/// 与现役 retrieval_v21.dart 并列，按 ActiveMode 分发（SearchService 消费）。
/// 双源：visual_vec（跨模态 768）+ ocr_full_vec（文本模态 768）。
class LocalRetrievalRunner {
  LocalRetrievalRunner({
    required this.visualVec,
    required this.ocrVec,
    required this._textEmbed,
  });

  final Future<Float32List> Function(String) _textEmbed;
  final VecStore visualVec;
  final OcrFullVecDao ocrVec;

  Future<SearchResult> run(String query) async {
    final qVec = await _textEmbed(query);

    // 防御：查询向量必须 768 维
    if (qVec.length != 768) {
      throw StateError(
          'local retrieval query dim=768 expected, got ${qVec.length}');
    }

    // 双源 topK（各取 2× 候选，融合后截断）
    final visHits = visualVec.topK(qVec, 24 * 2);
    final ocrMap = ocrVec.loadAll();
    final ocrHits = visualVec.topK(qVec, 24 * 2, corpus: ocrMap);

    // 加权融合
    final fused = _fuse(visHits, ocrHits);

    // 空库判定
    return SearchResult(
      query: query,
      verdict: fused.isEmpty ? 'no_result' : 'ok',
      items: fused.isEmpty
          ? const <SearchItem>[]
          : fused
              .take(24)
              .map((h) => SearchItem(
                    photoId: h.photoId,
                    score: h.score,
                    source: 'local_fused',
                  ))
              .toList(),
      imagesSent: 0,
      cacheHits: 0,
      tier: 'vector_only',
      degraded: false,
      mode: 'local',
    );
  }

  /// 加权融合：同 photoId 合并分（visWeight*visCos + ocrWeight*ocrCos），
  /// 单源=该源分×权重。同分按 photoId 字典序稳定排序。
  List<VecHit> _fuse(List<VecHit> visHits, List<VecHit> ocrHits) {
    final scores = <String, double>{};

    for (final h in visHits) {
      scores[h.photoId] =
          (scores[h.photoId] ?? 0.0) + kLocalVisWeight * h.score;
    }
    for (final h in ocrHits) {
      scores[h.photoId] =
          (scores[h.photoId] ?? 0.0) + kLocalOcrWeight * h.score;
    }

    final fused = scores.entries
        .map((e) => VecHit(photoId: e.key, score: e.value))
        .toList();

    // 稳定排序：score 降序，同分按 photoId 升序
    fused.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      return cmp != 0 ? cmp : a.photoId.compareTo(b.photoId);
    });

    return fused;
  }
}

// B2 T2 标定常量（台账引用：.internal-notes/sdd/2026-10-28-local-mode-b2/calibration/report.md）
// 权重网格 F1@10 最大点：vis=0.7, ocr=0.3（100 查询 × 95 样本，GT=云档 visual_vec top-24）
const double kLocalVisWeight = 0.7;
const double kLocalOcrWeight = 0.3;
