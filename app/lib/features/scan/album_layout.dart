library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/photo_meta.dart';

/// 相册版式（2026-10-10 用户拍板）：3/4/5 列网格 + 两列瀑布流。
enum AlbumLayout {
  grid3,
  grid4,
  grid5,
  staggered;

  /// 默认档（2026-11-26 R1-2）：三列网格，主相册观感不变。
  static const AlbumLayout defaultLayout = AlbumLayout.grid3;

  /// 从持久化字符串解析，脏值回退默认档。
  static AlbumLayout fromString(String s) => switch (s) {
        '3' => AlbumLayout.grid3,
        '4' => AlbumLayout.grid4,
        '5' => AlbumLayout.grid5,
        'staggered' => AlbumLayout.staggered,
        _ => () {
          debugPrint('[album] AlbumLayout.fromString: 脏值 "$s" 回退默认 ${AlbumLayout.defaultLayout.name}');
          return AlbumLayout.defaultLayout;
        }(),
      };

  /// 持久化字符串（'3'|'4'|'5'|'staggered'）。
  String get toStorageString => switch (this) {
        AlbumLayout.grid3 => '3',
        AlbumLayout.grid4 => '4',
        AlbumLayout.grid5 => '5',
        AlbumLayout.staggered => 'staggered',
      };

  /// 网格列数（staggered→null）。
  int? get gridColumns => switch (this) {
        AlbumLayout.grid3 => 3,
        AlbumLayout.grid4 => 4,
        AlbumLayout.grid5 => 5,
        AlbumLayout.staggered => null,
      };

  /// 中文显示名。
  String get label => switch (this) {
        AlbumLayout.grid3 => '三列网格',
        AlbumLayout.grid4 => '四列网格',
        AlbumLayout.grid5 => '五列网格',
        AlbumLayout.staggered => '瀑布流',
      };
}

/// 相册版式持久化控制器（仿 albumMergeSettingsProvider 写法）。
class AlbumLayoutController extends StateNotifier<AlbumLayout> {
  AlbumLayoutController() : super(AlbumLayout.defaultLayout);

  static const _kKey = 'album_layout';
  static const _kLastGridKey = 'album_layout_last_grid';

  /// 上次用的网格档（瀑布流切回时恢复）；从未存过 = 默认档。
  AlbumLayout _lastGrid = AlbumLayout.defaultLayout;

  Future<void> load() async {
    // #54：SP 通道故障保默认档，不把异常抛进 provider 构造期。
    try {
      final sp = await SharedPreferences.getInstance();
      final last = sp.getString(_kLastGridKey);
      if (last != null && last != AlbumLayout.staggered.toStorageString) {
        _lastGrid = AlbumLayout.fromString(last);
      }
      state = AlbumLayout.fromString(
          sp.getString(_kKey) ?? AlbumLayout.defaultLayout.toStorageString);
    } catch (e) {
      debugPrint('[album-layout] 偏好读取失败: $e');
    }
  }

  Future<void> set(AlbumLayout layout) async {
    // 写失败不改内存态，避免 UI 谎报已保存（a7310de 先例）。
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_kKey, layout.toStorageString);
      if (layout != AlbumLayout.staggered) {
        await sp.setString(_kLastGridKey, layout.toStorageString);
        _lastGrid = layout;
      }
      state = layout;
    } catch (e) {
      debugPrint('[album-layout] 偏好写入失败: $e');
    }
  }

  /// 瀑布流 → 回上次的网格档（从未存过 = 默认档）；网格页「等高网格」钮用。
  Future<void> backToLastGrid() => set(_lastGrid);
}

/// 相册版式 Provider（默认档=三列网格）。
final albumLayoutProvider =
    StateNotifierProvider<AlbumLayoutController, AlbumLayout>(
        (ref) => AlbumLayoutController()..load());

/// 计算照片宽高比（w/h），非法→1.0，钳制 0.5..3.0 防极端长图。
double aspectOf(PhotoMeta meta) {
  if (meta.width <= 0 || meta.height <= 0) return 1.0;
  final raw = meta.width / meta.height;
  if (raw < 0.5) return 0.5;
  if (raw > 3.0) return 3.0;
  return raw;
}

/// 瀑布流列数 provider（从 SharedPreferences 读取，默认 2 列；U8 起与相册版式同住本文件）。
final waterfallColumnsProvider = StateNotifierProvider<WaterfallColumnsNotifier, int>((ref) {
  return WaterfallColumnsNotifier();
});

class WaterfallColumnsNotifier extends StateNotifier<int> {
  WaterfallColumnsNotifier() : super(2) {
    _load();
  }

  Future<void> _load() async {
    // #54：SP 通道故障保默认 2 列，不裸抛。
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getInt('waterfall_columns') ?? 2;
    } catch (e) {
      debugPrint('[waterfall-columns] 偏好读取失败: $e');
    }
  }

  Future<void> set(int columns) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('waterfall_columns', columns);
      state = columns;
    } catch (e) {
      debugPrint('[waterfall-columns] 偏好写入失败: $e');
    }
  }
}
