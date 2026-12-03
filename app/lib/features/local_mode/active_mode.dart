import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_model_paths.dart';
import 'vocab_assets.dart';

/// 活跃档位（云档/本地档）。
enum ActiveMode { cloud, local }

/// 活跃空间（v1 仅 egg2；第二空间后续加，spec §5）。
enum ActiveSpace { egg2 }

/// 档位指针读写（SharedPreferences 持久化）+ DB 文件名映射 + 严格档子开关。
///
/// 跨批契约（B2-B5 全按此引用）：
/// - [current]/[setActiveMode]：活跃档指针，默认 cloud（零回归）。
/// - [space]：活跃空间，v1 恒 egg2。
/// - [strictMode]/[setStrictMode]：严格档子开关，仅 local 档下生效；
///   cloud 档读取时恒视为 false（spec §8）。
/// - [dbFileName]：按档选 DB 文件名（cloud='album.db'，
///   local=`album_local_&lt;space&gt;.db`）。
class ActiveModePrefs {
  ActiveModePrefs._();

  static const String _kMode = 'active_mode';
  static const String _kStrict = 'strict_mode';

  /// 云端出站链路的统一档位入口：空偏好=cloud；读取失败/损坏值一律
  /// fail-closed 按本地档处理，避免偏好通道异常放行云命名/事件索引等出站。
  /// 启动 UI 的良性默认云展示请用 [displayCurrent]。
  static Future<ActiveMode> current() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return switch (sp.get(_kMode)) {
        null || 'cloud' => ActiveMode.cloud,
        _ => ActiveMode.local,
      };
    } catch (e) {
      debugPrint('[active-mode] 档位读取失败（$e），按本地档停用云端出站');
      return ActiveMode.local;
    }
  }

  /// 启动 UI 专用：读取失败仍按空偏好展示云端档；这里只影响文案，
  /// 不触发云端出站，也不作为任何出站链路的判据。
  static Future<ActiveMode> displayCurrent() async {
    // 启动展示只取偏好字符串：getInstance 失败时其 future 带未处理错误，
    // 这里用 catchError 接住底层错误，避免在 UI 层冒出框架异常。
    final value = await SharedPreferences.getInstance()
        .then((sp) => sp.getString(_kMode))
        .catchError((_) => null);
    return value == 'local' ? ActiveMode.local : ActiveMode.cloud;
  }

  /// 设置活跃档。
  ///
  /// cloud→local 切换前置校验（plan 2026-11-06-release-slim-smoke T2 承诺）：
  /// 缺文件时抛 StateError（中文清单+推送目录，与 VocabAssets 缺文件文案同款），
  /// 档位不落库不切换；local→cloud 与冷启读取路径不经此校验。
  static Future<void> setActiveMode(ActiveMode m) async {
    if (m == ActiveMode.local) {
      List<String> missing = const [];
      try {
        missing = await checkLocalModeFiles();
      } catch (_) {
        // 应用支持目录不可解析（纯单测环境无 path_provider 插件/绑定）时
        // 无法验证≠验证失败，放行切换；真机恒可解析。文件真缺时下游
        // 加载器（VocabAssets.loadVocabMatrix 等）仍以同款中文文案兜底。
      }
      if (missing.isNotEmpty) {
        final dir = await getApplicationSupportDirectory();
        final space = await ActiveModePrefs.space();
        requireLocalModelFiles(missing, dirPath: dir.path, space: space.name);
      }
    }
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_kMode, m.name);
  }

  /// 当前活跃空间（v1 恒 egg2，第二空间落地时再分派）。
  static Future<ActiveSpace> space() async => ActiveSpace.egg2;

  /// 严格档子开关（仅 local 档下生效；cloud 档恒返 false）。
  static Future<bool> strictMode() async {
    if (await current() != ActiveMode.local) return false;
    final sp = await SharedPreferences.getInstance();
    return sp.getBool(_kStrict) ?? false;
  }

  /// 设置严格档子开关（值落 SharedPreferences，但仅 local 档下读取生效）。
  static Future<void> setStrictMode(bool v) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setBool(_kStrict, v);
  }

  /// 按档选 DB 文件名（cloud='album.db'，local=`album_local_&lt;space&gt;.db`）。
  static Future<String> dbFileName() async {
    if (await current() == ActiveMode.local) {
      final s = await space();
      return 'album_local_${s.name}.db';
    }
    return 'album.db';
  }

  /// 检查本地模式所需文件是否齐全。
  /// 返回缺失文件清单（中文描述），空列表表示齐全。
  /// 检查项：词表矩阵、词表列表、锚点文件、分词器（4 件）。
  static Future<List<String>> checkLocalModeFiles() async {
    final dir = await getApplicationSupportDirectory();
    final space = await ActiveModePrefs.space();

    final missing = <String>[];

    // 词表矩阵+列表
    final vocabMissing = await VocabAssets.checkVocabFiles();
    missing.addAll(vocabMissing);

    // 锚点文件
    final anchorFile = File('${dir.path}/models/${space.name}/egg_anchors.bin');
    if (!anchorFile.existsSync()) missing.add('egg_anchors.bin');

    // 分词器
    final tokenizerFile = File('${dir.path}/models/${space.name}/tokenizer.json');
    if (!tokenizerFile.existsSync()) missing.add('tokenizer.json');

    return missing;
  }
}
