import 'package:flutter/services.dart';

/// 视频播放客户端：调系统播放器（ACTION_VIEW intent）。
class VideoPlayerClient {
  static const _channel = MethodChannel('app/video_player');

  /// 播放视频：path=文件路径，经由 FileProvider 转 content URI 授权。
  static Future<bool> playVideo(String path) async {
    try {
      final result = await _channel.invokeMethod<bool>('playVideo', {'path': path});
      return result ?? false;
    } on PlatformException {
      // 系统播放器未安装/文件不存在：不崩溃，返回 false
      return false;
    }
  }
}