import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import '../../core/platform/video_keyframe_client.dart';
import '../../core/utils/phash.dart';
import '../../core/utils/math_ext.dart';

/// 视频关键帧提取：调 Kotlin channel 拿帧 bitmaps → Dart 算 pHash → 场景切换检测 → 写 JPEG。
class VideoKeyframeExtractor {
  VideoKeyframeExtractor({required this.cacheDir});

  final Directory cacheDir;

  /// 提取关键帧：返关键帧文件路径列表（首帧必含，后续按场景切换）。
  Future<List<String>> extractKeyframes({
    required String assetId,
    required String uri,
    int maxK = 8,
  }) async {
    final frames = await VideoKeyframeClient.extractVideoKeyframes(
      uri: uri,
      maxK: maxK,
    );
    if (frames.isEmpty) return [];

    // 算每帧 pHash
    final phashes = <int>[];
    for (final bytes in frames) {
      final decoded = img.decodeImage(bytes);
      if (decoded == null) {
        phashes.add(0); // 解码失败占位
      } else {
        phashes.add(computePhash(decoded));
      }
    }

    // 场景切换检测：相邻帧 hamming>12
    final cutIndices = detectSceneCuts(phashes, threshold: 12);

    // 关键帧=首帧 + 每切换点一帧，上限 maxK
    final keyframeSet = <int>{0, ...cutIndices};
    final keyframeIndices = keyframeSet.toList()..sort();
    if (keyframeIndices.length > maxK) {
      keyframeIndices.removeRange(maxK, keyframeIndices.length);
    }

    // 写 JPEG 到 cache dir
    final paths = <String>[];
    for (var i = 0; i < keyframeIndices.length; i++) {
      final idx = keyframeIndices[i];
      final file = File('${cacheDir.path}/video_${assetId}_kf$i.jpg');
      await file.writeAsBytes(frames[idx], flush: true);
      paths.add(file.path);
    }

    return paths;
  }

  /// 场景切换检测：相邻帧 pHash hamming>threshold 的索引列表。
  /// 标记 @visibleForTesting 以便测试直接调用。
  @visibleForTesting
  static List<int> detectSceneCuts(List<int> phashes, {required int threshold}) {
    final cuts = <int>[];
    for (var i = 1; i < phashes.length; i++) {
      final distance = hammingDistance(phashes[i - 1], phashes[i]);
      if (distance > threshold) {
        cuts.add(i);
      }
    }
    return cuts;
  }
}