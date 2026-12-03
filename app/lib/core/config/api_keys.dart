import 'package:shared_preferences/shared_preferences.dart';

/// API 密钥存取（MVP：SharedPreferences 明文；加密存储留 S4 再议）。
///
/// judge key（qwen-vl）。embedding（Doubao）2026-09-17 退役，
/// rerank 2026-10-08 随 v2 链移除（生产恒 v21，无调用者）。
/// 未自定义时上层回退 AppConfig.default*Key 开发档。
class ApiKeysStore {
  static const _kJudge = 'api_keys.judge';

  static Future<Map<String, String>> load() async {
    final sp = await SharedPreferences.getInstance();
    return {
      'judge': sp.getString(_kJudge) ?? '',
    };
  }

  static Future<void> save({
    String? judge,
  }) async {
    final sp = await SharedPreferences.getInstance();
    if (judge != null) {
      // #150（即发即弃键写入）：旧代码 `judge.isEmpty ? sp.remove(...) :
      // sp.setString(...)` 把返回的 Future 丢掉，save() 于是先于磁盘落盘
      // 就完成——设置页的「已保存 / 已清除」可在一秒后写入失败时仍报成功。
      // 改为 await：写入失败会连带把异常抛给调用方，提示才与磁盘态一致。
      await (judge.isEmpty ? sp.remove(_kJudge) : sp.setString(_kJudge, judge));
    }
  }
}
