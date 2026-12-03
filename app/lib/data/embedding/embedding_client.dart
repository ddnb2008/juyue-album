import 'dart:io';
import 'dart:typed_data';

/// 视觉 embedding 客户端抽象（2026-09-17 向量切 WeMM 引入）。
///
/// 生产默认 [TongyiEmbeddingClient]（MaaS tongyi-embedding-vision-plus）；豆包实现保留
/// 仅作 debug A/B。检索 query 文本向量与库内照片向量必须同空间——
/// 换实现即换空间，不可混用（AppConfig.embeddingModel 是空间标识）。
abstract class EmbeddingClient {
  /// 向量化一批图片（断点续跑：doneIds 跳过）。返回失败 id 列表。
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  });

  /// 文本向量（检索 query / 事件索引 / tag 锚）。
  Future<Float32List> embedText(String text);

  /// 批量文本向量（事件索引重建用）。默认逐条循环；支持真批量的实现
  /// （Tongyi）覆写为单调用多条目。
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      [for (final t in texts) await embedText(t)];

  /// 单图向量（file bytes → 2048 维）。
  Future<Float32List> embedOne(File thumb);
}

/// 单张图片的向量化结果（photo_id = photo_meta.id，即 AssetEntity.id）。
class EmbeddingResult {
  const EmbeddingResult({required this.photoId, required this.vector});

  final String photoId;
  final Float32List vector;
}