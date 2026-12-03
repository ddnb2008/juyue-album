/// 下载前磁盘余量预检（纯决策，零平台通道）。
///
/// 余量由调用方注入（生产侧 T6 用 `df -k` 解析，单位字节）；本文件只做
/// 「待下字节 + zip 解压启发式增量 + 安全余量」与可用字节的比较。
/// 解压增量是启发式口径，不是完整公式：高压缩比 zip 需要清单显式声明
/// 解压后尺寸才能升级判据，当前清单 zip=0，故该分支只在合成夹具中出现。
library;

import 'model_asset_store.dart';
import 'model_manifest.dart';

/// 预检结果。
typedef SpaceCheckResult = ({
  bool ok,
  int requiredBytes,
  int availableBytes,
  String? message,
});

/// 安全余量默认 64MB（字节）。
const int kDefaultSafetyMarginBytes = 64 * 1024 * 1024;

/// 磁盘余量预检：可用量必须覆盖待下字节、zip 启发式增量与安全余量。
/// [availableBytes] <= 0（未知或耗尽）一律视为不足，零请求由调用方保证。
SpaceCheckResult checkDownloadSpace({
  required int availableBytes,
  required Iterable<ModelAsset> pending,
  int unzipSlackFactor = 2,
  int safetyMarginBytes = kDefaultSafetyMarginBytes,
}) {
  var required = safetyMarginBytes;
  for (final asset in pending) {
    required += asset.sizeBytes;
    if (asset.fileName.toLowerCase().endsWith('.zip')) {
      required += asset.sizeBytes * unzipSlackFactor;
    }
  }
  if (availableBytes >= required) {
    return (
      ok: true,
      requiredBytes: required,
      availableBytes: availableBytes,
      message: null,
    );
  }
  final needMb = (required / (1024 * 1024)).toStringAsFixed(1);
  final availableMb = (availableBytes / (1024 * 1024)).toStringAsFixed(1);
  return (
    ok: false,
    requiredBytes: required,
    availableBytes: availableBytes,
    message: '存储空间不足：还需 $needMb MB，可用 $availableMb MB。'
        '请清理空间或改用云端模式。',
  );
}

/// 待下载件：复用 store 的尺寸就绪判据，不另造状态判断。
Iterable<ModelAsset> pendingAssets(ModelGroup group, ModelAssetStore store) =>
    assetsFor(group).where((a) => !store.statusOf(a).isReady);
