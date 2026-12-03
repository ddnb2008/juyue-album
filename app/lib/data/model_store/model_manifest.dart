/// 本地模式模型清单（下载器唯一事实源）。
///
/// sha256/字节数逐件转录自
/// `.internal-notes/sdd/2026-11-08-model-downloader/p1/p1-report.md` 与
/// `p1/hosting-README.md`；URL 契约见同目录 hosting-README:51-55。
/// 设备名与消费方精确名查一一对应：组 A 落 `models/egg2/`（v1 活跃空间
/// 恒 egg2），组 B 落 `paddle_models/`。
library;

import 'dart:io';

/// 下载分组。
enum ModelGroup {
  /// 本地模式核心（egg2）：8 件，301,467,829 B。
  egg2('models/egg2'),

  /// 本地 OCR（PP-OCR）：3 件，31,114,837 B。
  paddle('paddle_models');

  const ModelGroup(this.deviceDir);

  /// 相对 getApplicationSupportDirectory() 的落盘目录。
  final String deviceDir;
}

/// 版本化目录的规范化组名（当前实现等于枚举名，作为单一解析点供未来扩展）。
String normalizedNameFor(ModelGroup group) => group.name;

/// 版本化落盘目录：v1 保持旧根路径兼容别名，v>=2 落 `{group.deviceDir}/vN`。
String versionDirFor(ModelGroup group, int version) =>
    version <= 1 ? group.deviceDir : '${group.deviceDir}/v$version';

/// 只读枚举 `{baseDir}/{group.deviceDir}` 下 `v<digits>` 目录名，升序去重。
/// 忽略 `.tmp`/`.bad` 等散文件与非 v 前缀目录，零文件读取、零删除。
List<int> installedVersions(ModelGroup group, Directory baseDir) {
  final dir = Directory('${baseDir.path}/${group.deviceDir}');
  if (!dir.existsSync()) return const <int>[];
  final versions = <int>{};
  for (final entity in dir.listSync(followLinks: false)) {
    if (entity is! Directory) continue;
    final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    final match = RegExp(r'^v([0-9]+)$').firstMatch(name);
    if (match == null) continue;
    final parsed = int.tryParse(match.group(1)!);
    if (parsed != null) versions.add(parsed);
  }
  final sorted = versions.toList()..sort();
  return sorted;
}

/// 逐组活跃版本：每组独立取盘上最大 vN，空集合恒 1（v1=根路径别名，不进目录
/// 列表）。跨组 max 会让单组 v2 污染另一组路径（R-F2），因此版本状态恒为
/// `Map<ModelGroup, int>`。纯只读、零删除；活跃版本真源恒为盘上 vN 目录。
Map<ModelGroup, int> activeVersionsFromInstalledDirs(
  Directory baseDir, {
  Iterable<ModelGroup> groups = ModelGroup.values,
}) => {
      for (final group in groups)
        group: _maxOrOne(installedVersions(group, baseDir)),
    };

int _maxOrOne(List<int> versions) =>
    versions.isEmpty ? 1 : versions.reduce((a, b) => a > b ? a : b);

/// 全部 v1 的逐组版本表（未解析/异常回落/测试默认）。
Map<ModelGroup, int> defaultActiveVersions() => {
      for (final group in ModelGroup.values) group: 1,
    };

/// 下载源类型：OSS 公共读托管的 4 个小件 vs ModelScope 逐文件 URL 的 7 个大件。
enum ModelSource { oss, modelScope }

/// 单件模型下载条目。
class ModelAsset {
  const ModelAsset({
    required this.group,
    required this.fileName,
    required this.repositoryPath,
    required this.url,
    required this.sizeBytes,
    required this.sha256,
    required this.source,
    this.version = 1,
  });

  /// 所属组。
  final ModelGroup group;

  /// 设备上的精确文件名（加载方按此名查；伴件名烤在图里，不可改）。
  final String fileName;

  /// 下载源内的精确路径（ModelScope=FilePath，OSS=对象名）。
  /// 与 [fileName] 不同即发生 rename 映射。
  final String repositoryPath;

  /// 完整下载 URL。
  final String url;

  /// 文档记载的精确字节数（下载后与落盘大小双闸）。
  final int sizeBytes;

  /// 小写 64 位 sha256；下载完成恒全量校验。
  final String sha256;

  /// 源类型（T4 未配置态分支用）。
  final ModelSource source;

  /// 该资产实例所属的清单版本；默认 1 保持全部现有调用点零改动。
  final int version;

  /// 相对设备支持目录的完整落盘路径（用 `/` 拼，Dart File 可直用）。
  /// 恒为 v1 兼容路径，与历史消费面逐件一致。
  String get devicePath => '${group.deviceDir}/$fileName';

  /// 指定版本下的完整落盘路径。v1 为根路径别名（物理落盘不变），
  /// v>=2 落 `{group.deviceDir}/vN/`，文件名恒定。
  String devicePathForVersion(int version) =>
      '${versionDirFor(group, version)}/$fileName';
}

/// OSS 公共读前缀（2026-11-08 已上线终验全绿）。
/// T4 收口填入真实值；空值仅作防御态，届时 [groupUnavailableReason] 会禁用
/// 受影响组的下载入口且不发起任何请求。
const ossModelBase = 'https://enrich-cache.oss-cn-shanghai.aliyuncs.com/model-dist/';

/// ModelScope 逐文件下载契约（P1 实证：Range 可用、零重定向）。
const modelScopeBase = 'https://modelscope.cn/api/v1/models/';
const eggRepoBase = '${modelScopeBase}onnx-community/embeddinggemma-2-ONNX/repo?FilePath=';
const paddleDetRepoBase = '${modelScopeBase}PaddlePaddle/PP-OCRv6_small_det_onnx/repo?FilePath=';
const paddleRecRepoBase = '${modelScopeBase}PaddlePaddle/PP-OCRv6_small_rec_onnx/repo?FilePath=';

/// 组 A：3 件 OSS 小件 + 文本塔 2 件（含 tokenizer.json 自 ModelScope）+ 视觉塔 2 件。
const egg2Assets = <ModelAsset>[
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'egg_vocab_matrix.bin',
    repositoryPath: 'egg_vocab_matrix.bin',
    url: '${ossModelBase}egg_vocab_matrix.bin',
    sizeBytes: 14085120,
    sha256: 'df4f94799146bc70fc7306c98c12c7cb11525938655884e6f8cd1eef99489d16',
    source: ModelSource.oss,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'egg_vocab_list.json',
    repositoryPath: 'egg_vocab_list.json',
    url: '${ossModelBase}egg_vocab_list.json',
    sizeBytes: 64832,
    sha256: 'c9c0d9f40680ae2b25055a99528fd932c26b1531d4c2fd174cd4a1f8ad402d55',
    source: ModelSource.oss,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'egg_anchors.bin',
    repositoryPath: 'egg_anchors.bin',
    url: '${ossModelBase}egg_anchors.bin',
    sizeBytes: 24576,
    sha256: 'd4bbe04a94526459c0521519506cae59c499227a5b694070dedf55f2a1334b03',
    source: ModelSource.oss,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'tokenizer.json',
    repositoryPath: 'tokenizer.json',
    url: '${eggRepoBase}tokenizer.json&Revision=master',
    sizeBytes: 32170510,
    sha256: '4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4',
    source: ModelSource.modelScope,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'model_q4f16.onnx',
    repositoryPath: 'onnx/model_q4f16.onnx',
    url: '${eggRepoBase}onnx/model_q4f16.onnx&Revision=master',
    sizeBytes: 495298,
    sha256: '53feeced79582d661e30adeaa9829cea90d92b1c78347e26fd123773580f71d0',
    source: ModelSource.modelScope,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'model_q4f16.onnx_data',
    repositoryPath: 'onnx/model_q4f16.onnx_data',
    url: '${eggRepoBase}onnx/model_q4f16.onnx_data&Revision=master',
    sizeBytes: 156862464,
    sha256: 'c39fbaa1fb4221f04beb82786a06b81999c514fd39e84fcd58ef79413c87fa56',
    source: ModelSource.modelScope,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    // 顶层 .onnx 改名安全；伴件 vision_encoder_q4f16.onnx_data 名字烤在图里，
    // 按 ONNX 相对模型路径解析（main.dart:466 同名替换惯例），绝不改。
    fileName: 'egg_vision_encoder_q4f16.onnx',
    repositoryPath: 'onnx/vision_encoder_q4f16.onnx',
    url: '${eggRepoBase}onnx/vision_encoder_q4f16.onnx&Revision=master',
    sizeBytes: 150693,
    sha256: '55975fba53928162eee37e9eea2a69965c10c0411ed14c24ea149efa55a8aa68',
    source: ModelSource.modelScope,
  ),
  ModelAsset(
    group: ModelGroup.egg2,
    fileName: 'vision_encoder_q4f16.onnx_data',
    repositoryPath: 'onnx/vision_encoder_q4f16.onnx_data',
    url: '${eggRepoBase}onnx/vision_encoder_q4f16.onnx_data&Revision=master',
    sizeBytes: 97614336,
    sha256: '842f996aff092e300c966266ae0cc60771c6ca16282fee04ca83f0f159bc6b33',
    source: ModelSource.modelScope,
  ),
];

/// 组 B：det/rec 从各 ModelScope 仓的 inference.onnx 改设备名；字典走 OSS。
const paddleAssets = <ModelAsset>[
  ModelAsset(
    group: ModelGroup.paddle,
    fileName: 'ppocr_keys_v6_small_utf8.txt',
    repositoryPath: 'ppocr_keys_v6_small_utf8.txt',
    url: '${ossModelBase}ppocr_keys_v6_small_utf8.txt',
    sizeBytes: 74947,
    sha256: 'b5f2bfe2bdd9448429e3e82b51c789775d9b42f2403d082b00662eb77e401c5d',
    source: ModelSource.oss,
  ),
  ModelAsset(
    group: ModelGroup.paddle,
    fileName: 'PP-OCRv6_small_det.onnx',
    repositoryPath: 'inference.onnx',
    url: '${paddleDetRepoBase}inference.onnx&Revision=master',
    sizeBytes: 9880512,
    sha256: 'd73e0058b7a8086bbd57f3d10b8bcd4ff95363f67e06e2762b5e814fe9c9410e',
    source: ModelSource.modelScope,
  ),
  ModelAsset(
    group: ModelGroup.paddle,
    fileName: 'PP-OCRv6_small_rec.onnx',
    repositoryPath: 'inference.onnx',
    url: '${paddleRecRepoBase}inference.onnx&Revision=master',
    sizeBytes: 21159378,
    sha256: '5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634',
    source: ModelSource.modelScope,
  ),
];

/// 全清单（组 A 8 + 组 B 3）。
const modelManifest = <ModelAsset>[...egg2Assets, ...paddleAssets];

/// 按组取清单。
List<ModelAsset> assetsFor(ModelGroup group) => [
      for (final a in modelManifest)
        if (a.group == group) a,
    ];

/// 组合计字节数（确认弹窗用）。
int totalBytesFor(ModelGroup group) => assetsFor(group)
    .fold<int>(0, (sum, a) => sum + a.sizeBytes);

/// 未配置态优雅降级：源基址为空时该组入口禁用并给出中文原因，零请求。
/// 基址可注入仅供单测覆盖防御分支；生产恒取上面两个 const（已上线，非空）。
String? groupUnavailableReason(
  ModelGroup group, {
  String ossBase = ossModelBase,
  String scopeBase = modelScopeBase,
}) {
  final assets = assetsFor(group);
  if (assets.any((a) => a.source == ModelSource.oss) && ossBase.isEmpty) {
    return 'OSS 模型下载源未配置，该组暂不可下载，请稍后更新应用。';
  }
  if (assets.any((a) => a.source == ModelSource.modelScope) && scopeBase.isEmpty) {
    return 'ModelScope 下载源未配置，该组暂不可下载，请稍后更新应用。';
  }
  return null;
}
