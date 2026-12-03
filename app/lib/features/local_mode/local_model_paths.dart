import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'active_mode.dart';
import 'tokenizer/hf_tokenizer.dart';
import '../../data/model_store/model_integrity.dart';
import '../../data/model_store/model_manifest.dart';

/// 缺文件 ritual 统一出口（T9⑦ 收敛，原四站点内联抛出）：
/// vocab_assets / active_mode / local_enrich_runner / tokenizer_assets 共用。
/// 报错文案以 active_mode 版为正典，逐字节保持（等价门=改前后四站点串落盘 diff=0）。
Never requireLocalModelFiles(
  List<String> missing, {
  required String dirPath,
  required String space,
}) {
  throw StateError(
      '本地模式缺文件：${missing.join('、')}，请推送到 $dirPath/models/$space/');
}

/// T26 消费前完整性闸（E19 收尾）：尺寸与清单一致的件做 sha256 对账，
/// 拦下「同尺寸损坏件被直读成 ORT 权重/分词器产出错误标签」这一下载双闸
/// （model_scope_downloader 全量校验 + model_asset_store 尺寸闸）后的唯一
/// 漏网形态。清单无名/文件缺失 → 既有路径不变（缺件走
/// requireLocalModelFiles ritual）；尺寸不符 = 已知坏件（截断/尾部损坏/
/// 版本不符），删件并抛错让下载器当作缺件重取，绝不送进 ORT；sha 不符 →
/// 与 vocab_assets 同款 StateError（校验失败请重新下载），不静默放行。
/// 判据单点在 [ModelIntegrity.verifyAsset]（paddle OCR 三件共用）；
/// 记忆化复用 ModelIntegrity（每文件每进程只算一次，勿放 build 路径）。
Future<void> _verifyManifestSha(
  Map<String, ModelAsset> assetsByName,
  File file,
  String name, {
  Map<String, String>? shaOverrides,
}) async {
  final asset = assetsByName[name];
  if (asset == null) return; // 清单无此名则无从校验
  await ModelIntegrity.verifyAsset(file, asset,
      shaOverride: shaOverrides?[name]);
}

/// 本地档模型文件布局（spec §5：`files/models/<space>/`）。
/// B5 下载器落地前的统一解析点；文件缺失返回 null（调用方决定日志/跳过）。
///
/// [baseDir] 参数仅供测试注入，生产调用传 null 走 getApplicationSupportDirectory()。
/// [shaOverrides] 仅供测试注入（文件名→期望 sha256），生产恒 null 走 modelManifest。
Future<({String vision, String text})?> localModelPaths({
  Directory? baseDir,
  Map<String, String>? shaOverrides,
}) async {
  final dir = baseDir ?? await getApplicationSupportDirectory();
  final space = await ActiveModePrefs.space();
  final modelDir = '${dir.path}/models/${space.name}';
  final v = File('$modelDir/egg_vision_encoder_q4f16.onnx');
  final t = File('$modelDir/model_q4f16.onnx');
  if (!v.existsSync() || !t.existsSync()) return null;
  // T26 完整性闸：两塔 4 件（.onnx + 烤名伴件 .onnx_data——外部数据才是
  // 权重本体，头件对了伴件坏照样出错误标签）对账清单尺寸与 sha。
  // 伴件本身若缺失，_verifyManifestSha 按「未下载」放行、不在此处扩权：
  // 头件存在而伴件不存在 = 下载未完成的既有降级路径；伴件存在但尺寸/
  // sha 不符 = 坏件，一律拒绝加载。
  final assetsByName = {for (final a in modelManifest) a.fileName: a};
  await _verifyManifestSha(
      assetsByName, v, 'egg_vision_encoder_q4f16.onnx',
      shaOverrides: shaOverrides);
  await _verifyManifestSha(
      assetsByName,
      File('$modelDir/vision_encoder_q4f16.onnx_data'),
      'vision_encoder_q4f16.onnx_data',
      shaOverrides: shaOverrides);
  await _verifyManifestSha(assetsByName, t, 'model_q4f16.onnx',
      shaOverrides: shaOverrides);
  await _verifyManifestSha(
      assetsByName,
      File('$modelDir/model_q4f16.onnx_data'),
      'model_q4f16.onnx_data',
      shaOverrides: shaOverrides);
  return (vision: v.path, text: t.path);
}

/// egg 空间分词器路径（`files/models/<space>/tokenizer.json`）；缺件返回 null。
/// [shaOverrides] 仅供测试注入，语义同 [localModelPaths]。
Future<String?> eggTokenizerPath({
  Directory? baseDir,
  Map<String, String>? shaOverrides,
}) async {
  final dir = baseDir ?? await getApplicationSupportDirectory();
  final space = await ActiveModePrefs.space();
  final t = File('${dir.path}/models/${space.name}/tokenizer.json');
  if (!t.existsSync()) return null;
  final assetsByName = {for (final a in modelManifest) a.fileName: a};
  await _verifyManifestSha(assetsByName, t, 'tokenizer.json',
      shaOverrides: shaOverrides);
  return t.path;
}

/// 加载 egg 分词器+身份门：词表≠262144=错件（assets/egg2 是 LFM 词表——验收7 根因）。
/// 错件抛 StateError 不静默——宁可降级不可再吃静默乱元。
Future<HfTokenizer> loadEggTokenizer({required String path}) async {
  final t = await HfTokenizer.fromFile(path);
  if (t.vocabSize != 262144) {
    throw StateError('egg tokenizer identity fail: vocab=${t.vocabSize} '
        '(expect 262144)——此件疑为 LFM 词表: $path');
  }
  return t;
}
