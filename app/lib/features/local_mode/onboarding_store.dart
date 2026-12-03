import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 首启引导页状态持久化（SharedPreferences + 标记文件双持久化）。
///
/// 键值语义：
/// - `'cloud'`：用户选了云端智能档
/// - `'local'`：用户选了本地离线档（模型已齐全）
/// - `'skip'`：用户点「稍后设置，先用云端档」，暂用云端档（随时可在设置切换）
/// - `'legacy'`：老用户升级（已有库），自动写入
///
/// 双持久化（2026-11-14 真机 release 首装实证）：该机型 SP 通道写入
/// 抛错，完成标记若只落 SP，router redirect 每次重读都判「未完成」，
/// 把用户静默弹回引导页（表现为「点开始使用无反应」）。故 [set] 同时
/// 落一份标记文件（path_provider 通道在该机已证活着——本地档缺件
/// 对话框正常弹出），[load] 在 SP 读不到值时以标记文件为准。
class OnboardingStore {
  const OnboardingStore({
    Future<Directory?> Function()? supportDir,
  }) : _supportDir = supportDir ?? _productionSupportDir;

  /// 应用支持目录（生产=插件通道；测试注入临时目录；null=文件兜底退位）。
  final Future<Directory?> Function() _supportDir;

  static Future<Directory?> _productionSupportDir() async {
    try {
      return await getApplicationSupportDirectory();
    } catch (e) {
      // 目录不可解析（path_provider 也坏）→ 文件兜底退位，SP 独扛。
      debugPrint('[onboarding] 应用目录不可解析，标记文件兜底不可用: $e');
      return null;
    }
  }

  static const String kOnboardingDone = 'onboarding_done_v1';

  /// 标记文件名（应用支持目录下；内容=choice 原值）。
  static const String markerFileName = 'onboarding_done.marker';

  File _markerIn(Directory dir) =>
      File('${dir.path}${Platform.pathSeparator}$markerFileName');

  /// 获取用户的首启选择（null = 未做过选择）。
  Future<String?> load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final v = sp.getString(kOnboardingDone);
      if (v != null && v.isNotEmpty) return v;
    } catch (e, st) {
      // SP 读失败/无值 → 标记文件兜底（见类注释）。
      debugPrint('[onboarding] 读取首启状态失败，走标记文件兜底: $e\n$st');
    }
    return _loadFromMarker();
  }

  Future<String?> _loadFromMarker() async {
    try {
      final dir = await _supportDir();
      if (dir == null) return null;
      final f = _markerIn(dir);
      if (!f.existsSync()) return null;
      final v = f.readAsStringSync();
      return v.isEmpty ? null : v;
    } catch (e, st) {
      // 文件也读不到 → fail-open（多显示一次引导页可接受，绝不阻塞冷启）。
      debugPrint('[onboarding] 读取标记文件失败: $e\n$st');
      return null;
    }
  }

  /// 写入用户的首启选择。
  Future<void> set(String choice) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(kOnboardingDone, choice);
    } catch (e, st) {
      // SP 写失败不阻塞应用：标记文件兜底（本次仍放行）。
      debugPrint('[onboarding] 写入首启状态失败（标记文件兜底）: $e\n$st');
    }
    try {
      final dir = await _supportDir();
      if (dir == null) return;
      _markerIn(dir).writeAsStringSync(choice, flush: true);
    } catch (e, st) {
      // 双写都失败不阻塞应用：本次仍放行，下次冷启再试。
      debugPrint('[onboarding] 写入标记文件失败: $e\n$st');
    }
  }

  /// 是否已完成引导（有键且非空 = 已做过选择）。
  Future<bool> hasDoneOnboarding() async {
    final choice = await load();
    return choice != null && choice.isNotEmpty;
  }
}
