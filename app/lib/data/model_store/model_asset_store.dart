/// 模型文件的磁盘态推导。
///
/// 状态判据=存在 + 大小等于清单字节数（D3：v1 不校验既有文件 sha）。
/// 下载路径恒做全量 sha256 校验（见 model_scope_downloader.dart）；
/// 经 model_integrity.dart 的 verifyAsset 消费的 8 件，尺寸与 sha 任一不符
/// 都会被删件，使这里回到 missing，重试下载才会真正重取。
/// 另三件（egg_vocab_matrix.bin / egg_vocab_list.json / egg_anchors.bin）由
/// 各自消费点自行对账，不经过删件支路；它们的就绪态仍按本文件的尺寸判据。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'model_manifest.dart';

/// 单件磁盘态。
enum ModelFileState { missing, ready }

/// 单件快照。
class ModelFileStatus {
  const ModelFileStatus({
    required this.asset,
    required this.state,
    required this.sizeBytes,
  });

  final ModelAsset asset;
  final ModelFileState state;
  final int sizeBytes;

  bool get isReady => state == ModelFileState.ready;
}

/// 纯磁盘态查询（baseDir 注入便于测试；生产由页面传应用支持目录）。
class ModelAssetStore {
  const ModelAssetStore(this.baseDir, {Map<ModelGroup, int>? activeVersions})
      : activeVersions = activeVersions ?? const <ModelGroup, int>{};

  /// getApplicationSupportDirectory() 的结果；子目录按 manifest 的 deviceDir。
  final Directory baseDir;

  /// 逐组活跃版本；v1=旧根路径别名，v>=2 落 `{group.deviceDir}/vN`。
  /// 空表项按 v1 解析（未激活组恒走兼容根路径）。
  final Map<ModelGroup, int> activeVersions;

  /// 单组活跃版本（缺省 v1）。
  int versionFor(ModelGroup group) => activeVersions[group] ?? 1;

  /// v1 兼容读口：保留旧页面/旧测试的单整数读法（含义=egg2 组活跃版本）。
  /// 生产内部一律走逐组 [versionFor]，跨组语义不得借本 getter 复活。
  int get activeVersion => versionFor(ModelGroup.egg2);

  /// v1 兼容异步读口：旧调用点拿单整数，真源仍为盘上逐组 vN 目录。
  /// 内部版本状态恒为逐组 Map，本别名只供尚未迁移的调用点过渡。
  static Future<int> activeVersionFromDisk(Directory baseDir) async {
    final versions = await activeVersionsFromDisk(baseDir);
    return versions[ModelGroup.egg2] ?? 1;
  }

  /// 盘上 vN 目录为唯一真源（逐组解析）；不可读/异常恒全部 v1 并记日志。
  static Future<Map<ModelGroup, int>> activeVersionsFromDisk(
    Directory baseDir,
  ) async {
    try {
      return activeVersionsFromInstalledDirs(baseDir);
    } catch (e) {
      debugPrint('[model-store] 活跃版本解析失败，回落 v1: $e');
      return defaultActiveVersions();
    }
  }

  /// 单件落盘 File（.tmp 恒在与此文件相同的目录）：按资产所属组取版本。
  File fileFor(ModelAsset asset) => fileForVersion(asset, versionFor(asset.group));

  /// 指定版本的单件落盘 File；v1 与旧 [fileFor] 路径逐字节一致。
  File fileForVersion(ModelAsset asset, int version) =>
      File('${baseDir.path}/${asset.devicePathForVersion(version)}');

  /// 单件状态：缺文件或大小不符=未下载。
  ModelFileStatus statusOf(ModelAsset asset) {
    final f = fileFor(asset);
    if (!f.existsSync()) {
      return ModelFileStatus(asset: asset, state: ModelFileState.missing, sizeBytes: 0);
    }
    final size = f.lengthSync();
    return ModelFileStatus(
      asset: asset,
      state: size == asset.sizeBytes ? ModelFileState.ready : ModelFileState.missing,
      sizeBytes: size,
    );
  }

  /// 整组状态（清单序）。
  List<ModelFileStatus> statusesFor(ModelGroup group) =>
      [for (final a in assetsFor(group)) statusOf(a)];

  /// 整组缺件文件名（T3 gating 用：组 A 八件齐才可切本地模式）。
  List<String> missingNames(ModelGroup group) => [
        for (final s in statusesFor(group))
          if (!s.isReady) s.asset.fileName,
      ];

  /// 两目标目录（孤儿 .tmp 清扫范围），按各组活跃版本分别解析。
  List<Directory> groupDirs() => [
        for (final g in ModelGroup.values)
          Directory('${baseDir.path}/${versionDirFor(g, versionFor(g))}'),
      ];

  /// 按显式版本解析两目标目录（单一路径真源 T1 的 versionDirFor）。
  List<Directory> groupDirsFor(int version) => [
        for (final g in ModelGroup.values) Directory('${baseDir.path}/${versionDirFor(g, version)}'),
      ];

  /// 仅保留活跃版本与「小于活跃版本的最大一个版本」，其余版本目录逐件清理。
  /// 返回被清理的版本号；遇未知文件整体跳过该版本，零递归删除。
  /// v1 无旧版可清，恒零操作。
  List<int> pruneOldVersions(ModelGroup group, {int keepPrevious = 1}) {
    final activeVersion = versionFor(group);
    if (activeVersion <= 1 || keepPrevious != 1) return const <int>[];
    final versions = installedVersions(group, baseDir);
    final keep = versions.where((v) => v < activeVersion).toList();
    if (keep.isEmpty) return const <int>[];

    // 只允许清单文件名及对应残片（`<file>.tmp` / `<file>.bad`）。
    // 自定义 `*.tmp` / `*.bad` 可能属于用户，必须整目录跳过（F-T4-MAJOR）。
    final knownNames = <String>{
      for (final a in assetsFor(group)) ...[
        a.fileName,
        '${a.fileName}.tmp',
        '${a.fileName}.bad',
      ],
    };
    final removed = <int>[];
    for (final v in keep.length > keepPrevious
          ? keep.sublist(0, keep.length - keepPrevious)
          : const <int>[]) {
      // v0 只作清理演练用的物理 vN 目录（T1 versionDirFor 的 v<=1 是下载
      // 目标别名，落根路径）；v>=2 与 groupDirsFor 共用单一解析点。
      final dir = v <= 1
          ? Directory('${baseDir.path}/${group.deviceDir}/v$v')
          : groupDirsFor(v)[ModelGroup.values.indexOf(group)];
      try {
        if (!dir.existsSync()) continue;
        final entries = dir.listSync(followLinks: false);
        if (entries.any((e) {
          if (e is! File) return true;
          final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
          return !knownNames.contains(name);
        })) {
          debugPrint('[model-store] 版本目录含未知文件，跳过清理 group=${group.name} v=$v');
          continue;
        }
        for (final e in entries) {
          (e as File).deleteSync();
        }
        // delete() 返回 Future，同步 API 丢弃它会让失败静默并误报 removed。
        dir.deleteSync();
      } on FileSystemException {
        // 不可读/枚举失败/删除失败一律跳过该版本：保留旧版好过误删或谎报 removed。
        debugPrint('[model-store] 版本目录不可读，跳过清理 group=${group.name} v=$v');
        continue;
      }
      removed.add(v);
    }
    return removed;
  }
}
