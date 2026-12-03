import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// SharedPreferences 二值 enum 持久化的泛型骨架（ocr_mode 使用）。
///
/// 约定：[values] 首项=默认值（缺键/未知值恒落默认），次项=可选项；
/// 落盘恒 `mode.name`（键名/读写时序不变）。
class EnumPrefsStore<T extends Enum> {
  const EnumPrefsStore(this.key, this.values);

  final String key;
  final List<T> values;

  /// 读档；通道异常返 null（设置瓦片消费面：null=禁用+「加载中」，不谎报档位 #275/#276）。
  /// 缺键/未知值仍返默认档（健康设备首装瓦片照常显示默认档，非 null）。
  Future<T?> loadOrNull() async {
    // 2026-11-14 真机 SP 通道死：读档抛错曾顶名「粗筛去重失败」（scan-recon §3）
    try {
      final sp = await SharedPreferences.getInstance();
      final v = sp.getString(key);
      return v == values[1].name ? values[1] : values.first;
    } catch (e) {
      debugPrint('[EnumPrefsStore:$key] 偏好读取失败: $e');
      return null;
    }
  }

  /// 管线消费面：任何故障都回落默认档，永不抛（review-v3 M2 裁决）。
  Future<T> load() async => await loadOrNull() ?? values.first;

  /// 写档；通道异常返 false 不抛（调用方如实反馈「未保存」）。
  Future<bool> save(T mode) async {
    try {
      final sp = await SharedPreferences.getInstance();
      return await sp.setString(key, mode.name);
    } catch (e) {
      debugPrint('[EnumPrefsStore:$key] 偏好写入失败: $e');
      return false;
    }
  }
}
