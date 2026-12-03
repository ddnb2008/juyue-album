import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/db/app_database.dart';
import 'active_mode.dart';

/// 本地档 DB 首次建库引导（同 schema 族，与云档物理隔离）。
///
/// 跨批契约：SharedPreferences 键 `local_db_initialized_egg2`（B5 下载向导
/// 直接读此键判定首次切档）。
class LocalDbBootstrap {
  LocalDbBootstrap._();

  /// 跨批契约键名（B5 直接读本键，不得改名）。
  static const String egg2FlagKey = 'local_db_initialized_egg2';

  /// 幂等引导：若本地档 DB 文件不存在 → `AppDatabase.openAt` 创建
  /// （schema 迁移自动跑）→ 置位旗标；已存在 → 跳过。
  ///
  /// 始终创建本地档 DB（`album_local_<space>.db`），不受当前 active_mode 指针影响。
  /// 返回 DB 文件路径供调用方诊断。
  ///
  /// [baseDir] 参数仅供测试注入，生产调用传 null 走 getApplicationSupportDirectory()。
  static Future<String> ensureInitialized({Directory? baseDir}) async {
    final dir = baseDir ?? await getApplicationSupportDirectory();
    final space = await ActiveModePrefs.space();
    final fileName = 'album_local_${space.name}.db';
    final file = File(p.join(dir.path, fileName));

    if (!file.existsSync()) {
      file.parent.createSync(recursive: true);
      final db = AppDatabase.openAt(file);
      db.close();
      final sp = await SharedPreferences.getInstance();
      await sp.setString(egg2FlagKey, 'true');
    }
    return file.path;
  }
}
