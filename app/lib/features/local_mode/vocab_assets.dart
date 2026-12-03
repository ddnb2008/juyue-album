import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'active_mode.dart';
import 'local_model_paths.dart';
import '../../data/model_store/model_integrity.dart';
import '../../data/model_store/model_manifest.dart';

/// Loads the EmbeddingGemma text-tower vocab matrix + tag list from device storage.
///
/// Matrix: raw float32 little-endian, row-major, shape (count, 768), row-wise L2-normalized.
/// List: JSON array of tags, parallel to matrix rows.
///
/// 本地模式专用，文件位于 `files/models/egg2/` 目录下：
/// - egg_vocab_matrix.bin (14M, 4585×768 f32)
/// - egg_vocab_list.json (64K, tag names)
class VocabAssets {
  /// Load (tags, matrix) from device storage.
  /// Matrix is Float32List view over the loaded buffer.
  /// Returns structured error if files are missing (Chinese message).
  static Future<(List<String>, Float32List)> loadVocabMatrix() async {
    final dir = await getApplicationSupportDirectory();
    final space = await ActiveModePrefs.space();

    final matrixFile = File('${dir.path}/models/${space.name}/egg_vocab_matrix.bin');
    final listFile = File('${dir.path}/models/${space.name}/egg_vocab_list.json');

    final missing = await checkVocabFiles();
    if (missing.isNotEmpty) {
      requireLocalModelFiles(missing, dirPath: dir.path, space: space.name);
    }

    // T13 消费前完整性闸：sha 以 manifest 为唯一事实源，同尺寸损坏件在此拦下。
    // 首次校验 14MB 约 270ms，ModelIntegrity 记忆化后同文件每进程只算一次。
    final assetsByName = <String, ModelAsset>{
      for (final a in modelManifest) a.fileName: a,
    };
    for (final (file, name) in [
      (matrixFile, 'egg_vocab_matrix.bin'),
      (listFile, 'egg_vocab_list.json'),
    ]) {
      final asset = assetsByName[name];
      if (asset == null) continue; // 清单无此名则无从校验（当前清单两件齐备）
      if (!await ModelIntegrity.verifyFile(file, asset.sha256)) {
        throw StateError('模型文件校验失败：$name 内容与清单不一致，请在设置中重新下载');
      }
    }

    final results = await Future.wait([
      listFile.readAsString(),
      matrixFile.readAsBytes(),
    ]);

    final listJson = results[0] as String;
    final matrixBytes = results[1] as Uint8List;

    final tags = (jsonDecode(listJson) as List<dynamic>).cast<String>();
    final matrix = Float32List.view(
      matrixBytes.buffer,
      matrixBytes.offsetInBytes,
      matrixBytes.lengthInBytes ~/ 4,
    );
    return (tags, matrix);
  }

  /// Check if vocab files exist in device storage.
  /// Returns list of missing file names (empty if all present).
  static Future<List<String>> checkVocabFiles() async {
    final dir = await getApplicationSupportDirectory();
    final space = await ActiveModePrefs.space();

    final missing = <String>[];
    final matrixFile = File('${dir.path}/models/${space.name}/egg_vocab_matrix.bin');
    final listFile = File('${dir.path}/models/${space.name}/egg_vocab_list.json');

    if (!matrixFile.existsSync()) missing.add('egg_vocab_matrix.bin');
    if (!listFile.existsSync()) missing.add('egg_vocab_list.json');

    return missing;
  }
}
