import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'model_asset_store.dart';
import 'model_manifest.dart';

/// 组 A 全 8 件（含两塔 4 件）的磁盘态门。
///
/// `ActiveModePrefs.checkLocalModeFiles` 只查 4 门禁件，保留为旧路径守卫；
/// UI 切档恒走这里，缺塔件不得切进空转的本地模式。
Future<List<String>> missingLocalModeAssets({Directory? baseDir}) async {
  final dir = baseDir ?? await getApplicationSupportDirectory();
  return ModelAssetStore(dir).missingNames(ModelGroup.egg2);
}
