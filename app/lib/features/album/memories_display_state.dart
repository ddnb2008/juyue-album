library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本地日期键 'YYYY-MM-DD'（零填充，避免时区/格式漂移）。
String memoryDateKey(DateTime now) {
  final y = now.year.toString().padLeft(4, '0');
  final m = now.month.toString().padLeft(2, '0');
  final d = now.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// 回忆条是否应当展开（纯函数，零副作用）。
///
/// - `groupCount == 0` → false（无内容可展）
/// - `lastShown == null` → true（首次）
/// - `lastShown` 是脏值（空串/非日期/未来日期）→ true + debugPrint，fail-open
/// - `lastShown != 当前本地日` → true（跨日）
/// - 同日 → false
bool shouldExpandMemories({
  required DateTime now,
  String? lastShown,
  required int groupCount,
}) {
  if (groupCount <= 0) return false;
  final todayKey = memoryDateKey(now);
  if (lastShown == null) return true;
  // 只认 memoryDateKey 自己写出的 'YYYY-MM-DD'；其余（含 '20261109'、
  // 带时区偏移的串）一律脏值 fail-open。DateTime.parse 会把它们解析成今天
  // 或相邻日，造成时区/格式漂移，反而把当日首次判成已展示。
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(lastShown)) {
    debugPrint('[memories] lastShown 脏值 "$lastShown"，fail-open 展开');
    return true;
  }
  // 未来日期视为脏值 fail-open（零填充日键字典序即时间序）。
  if (lastShown.compareTo(todayKey) > 0) {
    debugPrint('[memories] lastShown 未来日期 "$lastShown"，fail-open 展开');
    return true;
  }
  return lastShown != todayKey;
}

/// SharedPreferences 键：上次展开回忆条的本地日期。
const kMemoriesLastExpandedDateKey = 'memories_last_expanded_date';

/// 回忆条日期持久化（仿 album_layout.dart AlbumLayoutController.load/set）。
class MemoriesDateStore {
  Future<String?> lastExpandedDate() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return sp.getString(kMemoriesLastExpandedDateKey);
    } catch (e, st) {
      debugPrint('[memories] lastExpandedDate 读失败: $e\n$st');
      return null;
    }
  }

  Future<void> markExpandedToday(DateTime now) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(kMemoriesLastExpandedDateKey, memoryDateKey(now));
    } catch (e, st) {
      // 写失败仍展开本次，下次重启再尝试；fail-open 不弹错。
      debugPrint('[memories] markExpandedToday 写失败: $e\n$st');
    }
  }
}

/// 会话级展开态（**不加 autoDispose**：memoriesProvider 是 autoDispose，
/// 切 tab 会重算，挂它身上会每次误判为「当日首次」）。
/// null=未读盘；true=展开；false=用户已手动收起。
final memoriesSessionExpandedProvider = StateProvider<bool?>((ref) => null);
