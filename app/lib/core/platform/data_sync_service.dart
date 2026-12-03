import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// T4 dataSync 前台服务客户端：跑活时挂通知保进程。
/// 失败降级不崩（PlatformException/MissingPluginException 只记日志）。
class DataSyncService {
  static const _channel = MethodChannel('app/task');

  static bool _running = false;

  /// 启动前台服务（幂等：已在跑则跳过）。
  static Future<void> start() async {
    if (_running) {
      debugPrint('[dataSync-service] already running, skip');
      return;
    }
    try {
      await _channel.invokeMethod('startDataSync');
      _running = true;
      debugPrint('[dataSync-service] started');
    } on PlatformException catch (e) {
      // 降级不崩：服务启动失败只记日志，不阻塞扫描。
      debugPrint('[dataSync-service] start failed: ${e.code} ${e.message}');
    } on MissingPluginException {
      // 测试环境/非 Android 平台：静默。
      debugPrint('[dataSync-service] plugin not available');
    } catch (e) {
      debugPrint('[dataSync-service] unexpected error: $e');
    }
  }

  /// 停止前台服务（幂等：未跑则跳过）。
  static Future<void> stop() async {
    if (!_running) {
      debugPrint('[dataSync-service] not running, skip');
      return;
    }
    try {
      await _channel.invokeMethod('stopDataSync');
      _running = false;
      debugPrint('[dataSync-service] stopped');
    } on PlatformException catch (e) {
      debugPrint('[dataSync-service] stop failed: ${e.code} ${e.message}');
    } on MissingPluginException {
      debugPrint('[dataSync-service] plugin not available');
    } catch (e) {
      debugPrint('[dataSync-service] unexpected error: $e');
    }
  }

  /// 当前是否运行中（测试用）。
  @visibleForTesting
  static bool get isRunning => _running;

  /// 重置状态（测试用）。
  @visibleForTesting
  static void reset() {
    _running = false;
  }
}
