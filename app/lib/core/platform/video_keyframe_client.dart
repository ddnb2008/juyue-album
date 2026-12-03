/// 视频关键帧提取通道：Dart 侧薄封装。
/// 原生侧=MainActivity 的 app/video_keyframes channel（MediaMetadataRetriever 抽帧）。
library;

import 'package:flutter/services.dart';

class VideoKeyframeClient {
  static const _channel = MethodChannel('app/video_keyframes');

  /// 从视频提取关键帧（JPEG 字节列表）。
  ///
  /// [uri] 视频 URI（如 content://media/...）
  /// [maxK] 最大关键帧数，默认 8
  ///
  /// 返回 JPEG 字节列表，失败时返回空列表。
  static Future<List<Uint8List>> extractVideoKeyframes({
    required String uri,
    int maxK = 8,
  }) async {
    try {
      final result = await _channel.invokeMethod<List<dynamic>>(
        'extractVideoKeyframes',
        {'uri': uri, 'maxK': maxK},
      );
      if (result == null) return [];
      return result.cast<Uint8List>();
    } on PlatformException {
      return [];
    } on MissingPluginException {
      return [];
    }
  }
}