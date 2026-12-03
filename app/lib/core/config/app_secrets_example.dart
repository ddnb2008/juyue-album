/// app_secrets.dart 模板——复制为本目录下 app_secrets.dart 并填真值。
/// 本文件可提交；真值文件已被 .gitignore 排除。
class AppSecrets {
  /// MaaS 多模态 embedding 端点（图/文同端点同空间）。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String maasEmbeddingUrl = 'https://example.invalid/embeddings';
  static const String maasKey = '<你的 MaaS key>';
  static const String baiduOcrToken = '<你的百度 AI Studio OCR token（可选）>';
  /// 聚合 enrich FC 完整路径（POST 本 URL，health() 替换尾段探活）。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String enrichUrl = 'https://example.invalid/api/v1/enrich';
  static const String enrichToken = '<你的聚合 FC 鉴权 token>';

  /// 兼容模式文本向量端点；留空=文本向量相关功能不可用。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String textEmbUrl = 'https://example.invalid/text-embeddings';

  /// 判官与命名用 MaaS 基址；留空=相关功能不可用。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String plusBaseUrl = 'https://example.invalid/v1/chat/completions';

  /// 命名模型端点；留空=事件命名不可用。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String namingUrl = 'https://example.invalid/v1/chat/completions';

  /// 载体判定端点；留空=载体判定不可用。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String soUrl = 'https://example.invalid/v1/chat/completions';

  /// 智谱开放平台 key（M6 agent 大脑+看图通道）。
  static const String zhipuKey = '<你的智谱 key>';

  /// 调试包专用测试 key：留空=沿用生产 key；release 包永不使用。
  static const String zhipuKeyDebug = '';

  /// 人脸 FC 端点（2026-10-20 云端 r100 管线）。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String faceEndpoint = 'https://example.invalid/face';

  /// 聚类 FC 端点 URL（裸域名或完整 /cluster 路径皆可；留空串=禁用云端分支）。
  /// 模板默认是占位地址（example.invalid），必须替换；留空=该功能不可用。
  static const String fcClusterUrl = 'https://example.invalid/cluster';
}
