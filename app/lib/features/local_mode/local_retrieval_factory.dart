import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/db/app_database.dart';
import 'egg_text_embed.dart';
import 'local_db_bootstrap.dart';
import 'local_model_paths.dart';
import 'local_retrieval.dart';
import 'ort_client.dart';

/// 本地档检索 runner 工厂（生产路径）。
///
/// 模型缺失→返 null（调用方降级返 no_result，不抛异常）。
/// 模型存在→构造 OrtClient+HfTokenizer+EggTextEmbed→LocalRetrievalRunner。
/// 任何构造异常（DB/ORT/tokenizer）→catch 并返 null（降级路径，不裸抛进 agent 工具）。
///
/// [baseDir] 参数仅供测试注入，生产调用传 null 走 getApplicationSupportDirectory()。
/// [shaOverrides] 仅供测试注入（文件名→期望 sha256），语义同 [localModelPaths]；
/// 生产恒 null 走 modelManifest 真值。
Future<LocalRetrievalRunner?> buildLocalRetrievalRunner({
  Directory? baseDir,
  Map<String, String>? shaOverrides,
}) async {
  try {
    // 1) 检查模型文件
    final paths =
        await localModelPaths(baseDir: baseDir, shaOverrides: shaOverrides);
    if (paths == null) return null; // 模型缺失→降级

    // 2.5) egg 分词器（身份门内建；缺失/错件→降级返 null，不产乱元检索）
    final tokPath =
        await eggTokenizerPath(baseDir: baseDir, shaOverrides: shaOverrides);
    if (tokPath == null) {
      debugPrint('[local-retrieval] tokenizer 缺失: files/models/egg2/tokenizer.json（检索降级）');
      return null;
    }

    // 2) 打开本地档 DB（独立于活跃档指针）
    final localDbPath = await LocalDbBootstrap.ensureInitialized(baseDir: baseDir);
    final localDb = AppDatabase.openAt(File(localDbPath));

    // 3) 构造文本嵌入栈（分词器=files/models/egg2/tokenizer.json+身份门，勿抄 fromAssets——那件是 LFM 词表）
    final ortClient = OrtClient(modelKey: 'egg2', modelPath: paths.text);
    final tokenizer = await loadEggTokenizer(path: tokPath);
    final textEmbed = EggTextEmbed(ortClient, tokenizer);

    // 4) 构造 runner
    return LocalRetrievalRunner(
      visualVec: localDb.visualVec,
      ocrVec: localDb.ocrFullVec,
      textEmbed: textEmbed.embed,
    );
  } catch (e) {
    // 任何异常（DB open/ORT init/tokenizer load）→降级返 null
    // 不裸抛进 agent 工具，调用方降级返 no_result
    debugPrint('[local-retrieval] factory degrade: $e');
    return null;
  }
}
