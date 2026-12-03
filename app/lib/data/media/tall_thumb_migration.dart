import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/db/app_database.dart';
import '../../core/utils/img_hash.dart';
import '../../core/utils/phash.dart';
import '../../data/media/preprocessor.dart';
import 'package:image/image.dart' as img;

/// 生产环境文件路径解析器（通过 photo_manager 获取原图路径）。
Future<String?> resolveFilePathFromPhotoManager(String assetId) async {
  final asset = await AssetEntity.fromId(assetId);
  if (asset == null) return null;
  final file = await asset.file;
  return file?.path;
}

/// 存量长图一次性迁移（Task L2）：对 height > 2*width 的存量照片，
/// 重生成顶部切片缩略图（512×1024）并重算 pHash + dHash（均为 crop
/// 基准），使迁移行的两列哈希基准与新扫（preprocessor 同图双算）/
/// 复用三路一致；dedup 事前合并层要求两列同基准。
///
/// 完成后置位 SharedPreferences 旗标 `tall_thumb_crop_v2`；失败/中断
/// 下次启动重试（幂等：重生成+重算可安全重入）。
///
/// **v1→v2 换版的理由**：v1 那轮只重算 phash、不重算 dhash，已跑过 v1 的
/// 设备（2026-10-17 批，含现役模拟器）存量行是「phash=裁片基准 +
/// dhash=整图基准」的混血；而 dedup stage1 是双验（dHash≤max 且
/// pHash≤max），混血行拿两个不同基准的哈希比对会静默漏并，且重扫按 sha
/// 复用不重算 dhash——没有任何自愈路径。沿用 v1 旗标会让这批设备直接
/// skip，双算等于死代码。换版后一次性重入，两列同基准才成立。
///
/// 日志前缀：[tall-thumb-migration]（设备验证 grep 用）。
///
/// [resolveFilePath] 用于获取原图文件路径（生产环境走 photo_manager，
/// 测试环境可注入 mock）。
Future<void> runTallThumbMigration({
  required AppDatabase db,
  required Directory thumbsDir,
  Future<String?> Function(String assetId)? resolveFilePath,
}) async {
  final resolver = resolveFilePath ?? resolveFilePathFromPhotoManager;
  const logTag = '[tall-thumb-migration]';
  const flagKey = 'tall_thumb_crop_v2';

  try {
    // 检查旗标（已完成则跳过）
    final sp = await SharedPreferences.getInstance();
    if (sp.getBool(flagKey) == true) {
      debugPrint('$logTag flag already set, skipping');
      return;
    }

    // 查询所有 tall 行（deleted=0, height > 2*width, width > 0）
    final tallRows = db.db.select('''
      SELECT id, width, height, orientation, thumb_path
      FROM photo_meta
      WHERE deleted = 0
        AND height > 2 * width
        AND width > 0
    ''');

    if (tallRows.isEmpty) {
      debugPrint('$logTag no tall rows found, setting flag');
      await sp.setBool(flagKey, true);
      return;
    }

    debugPrint('$logTag found ${tallRows.length} tall rows to migrate');

    var successCount = 0;
    var failCount = 0;

    for (final row in tallRows) {
      final assetId = row['id'] as String;
      final srcW = row['width'] as int;
      final srcH = row['height'] as int;
      final orientation = row['orientation'] as int? ?? 1;

      try {
        // 获取原图文件路径（通过注入的解析器）
        final filePath = await resolver(assetId);

        if (filePath == null || !File(filePath).existsSync()) {
          debugPrint('$logTag source file not available: $assetId');
          failCount++;
          continue;
        }

        // 使用纯 Dart 图像处理生成缩略图（避免平台特定依赖）
        await _generateTallThumbPureDart(
          assetId: assetId,
          srcW: srcW,
          srcH: srcH,
          orientation: orientation,
          filePath: filePath,
          thumbsDir: thumbsDir,
        );

        // 从新生成的缩略图一次解码双算（与 preprocessor 的新扫口径一致）
        final thumbFile = File(p.join(thumbsDir.path, '$assetId.jpg'));
        if (!thumbFile.existsSync()) {
          debugPrint('$logTag thumb file missing after write: $assetId');
          failCount++;
          continue;
        }

        final thumbBytes = await thumbFile.readAsBytes();
        final hashes = await Isolate.run(() {
          final decoded = img.decodeImage(thumbBytes);
          if (decoded == null) return (null, null);
          return (computePhash(decoded), computeDhash(decoded));
        });
        final newPhash = hashes.$1;
        final newDhash = hashes.$2;
        if (newPhash == null || newDhash == null) {
          debugPrint('$logTag failed to decode thumb: $assetId');
          failCount++;
          continue;
        }

        // 两列同一语句更新（sha 列零改动）
        db.db.execute(
          'UPDATE photo_meta SET phash = ?, dhash = ? WHERE id = ?',
          [newPhash, newDhash, assetId],
        );

        successCount++;
      } catch (e, st) {
        debugPrint('$logTag error migrating $assetId: $e');
        debugPrint('$logTag stack: $st');
        failCount++;
        // 继续处理下一行（单行失败不中断整体迁移）
      }
    }

    debugPrint('$logTag completed: $successCount success, $failCount failed');

    // 仅当全部成功时置旗标
    if (failCount == 0) {
      await sp.setBool(flagKey, true);
      debugPrint('$logTag flag set: $flagKey');
    } else {
      debugPrint('$logTag flag NOT set (failures occurred), will retry next launch');
    }
  } catch (e, st) {
    debugPrint('$logTag fatal error: $e');
    debugPrint('$logTag stack: $st');
    // 旗标保持未置，下次启动重试
  }
}

/// 纯 Dart 实现：生成 tall 图像的顶部切片缩略图（512×1024）。
///
/// 使用 image 包进行缩放和裁切，避免平台特定依赖（FlutterImageCompress）。
/// 与 L1 helper 的裁切逻辑一致（复用 tallTopCropThumbFromScaled）。
Future<void> _generateTallThumbPureDart({
  required String assetId,
  required int srcW,
  required int srcH,
  required int orientation,
  required String filePath,
  required Directory thumbsDir,
}) async {
  // 读取源图像
  final srcBytes = await File(filePath).readAsBytes();
  final srcImg = await Isolate.run(() => img.decodeImage(srcBytes));
  if (srcImg == null) {
    throw StateError('Failed to decode source image: $assetId');
  }

  // 缩放到目标宽度 512（保持宽高比）
  const targetW = 512;
  const targetH = 1024;
  final scaled = await Isolate.run(() {
    return img.copyResize(srcImg, width: targetW);
  });

  // 编码为 JPEG
  final scaledBytes = await Isolate.run(() {
    return img.encodeJpg(scaled, quality: 85);
  });

  // 调用 L1 的裁切逻辑（纯 Dart，可测试）
  final thumbBytes = await tallTopCropThumbFromScaled(
    scaled: Uint8List.fromList(scaledBytes),
    targetW: targetW,
    targetH: targetH,
    orientation: orientation,
  );

  // 同目录 .tmp + 原子 rename（与模型下载器同一约定）：并发读者只会
  // 看到旧图或完整新图，不会读到写了一半的 JPEG。
  final thumbFile = File(p.join(thumbsDir.path, '$assetId.jpg'));
  final tmp = File(p.join(thumbsDir.path, '$assetId.jpg.tmp'));
  try {
    await tmp.writeAsBytes(thumbBytes, flush: true);
    await tmp.rename(thumbFile.path);
  } catch (_) {
    try {
      await tmp.delete();
    } catch (_) {}
    rethrow;
  }
}
