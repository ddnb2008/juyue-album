/// P2 增量漂移自动全量重聚策略（2026-10-25）。
///
/// 累计新增照片达到阈值或聚类算法版本变更时触发全量重聚（recluster）。
/// SharedPreferences 持久化计数器与版本号（模式仿 TimeGranularity）。
///
/// 触发条件（OR）：
/// - photos_since_last_recluster >= kReclusterThreshold（200）
/// - last_recluster_version < kCurrentVersion（升级后首次必触发）
///
/// 调用方：pipeline_controller 三分支汇合后、modality 阶段前。
/// todo=0 也必须检查（版本触发通道）。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class ReclusterPolicy {
  ReclusterPolicy._();

  static const String _kPhotoCountKey = 'photos_since_last_recluster';
  static const String _kVersionKey = 'last_recluster_version';
  static const String _kCompositeKey = 'recluster_state';

  /// 累计新增照片阈值（实证：552 真库增量漂移约 200 张后分组质量下降）。
  static const int kReclusterThreshold = 200;

  /// 聚类算法版本号。算法/阈值变更时 bump（如 P1 守卫上线=1）。
  /// 现网安装从未记录版本（默认 0）→ 升级后首次管线运行必触发一次全量重聚。
  /// version 2 = 本地档标定 mergeCos（doc 0.88 / visual 0.92，2026-11-01）。
  /// v3（宽度门 + embed_fp 落库）不 bump 本常量：回填触发只看指纹缺席，
  /// 老库从未记录版本也不会因此无条件重跑；指纹齐全只差版本亦不重聚。
  static const int kCurrentVersion = 2;

  /// 是否需要为指纹缺席做一次全量重聚（与版本解耦的纯谓词）。
  /// 入参必须是 ClusterDao.loadFingerprints() 的全量 map（空串=ABSENCE 哨兵）。
  /// 空库（map 为空）也要聚一次以写实新簇指纹；任一簇指纹为空串同样触发；
  /// 全部非空则不再因升级重跑。顺序门接线由 pipeline_controller 在 enrich/
  /// 增量指派之前调用本谓词（T8），本类只提供判断。
  static bool needsFingerprintBackfill(Map<String, String> fingerprintsByCluster) {
    return fingerprintsByCluster.isEmpty ||
        fingerprintsByCluster.values.any((fp) => fp.isEmpty);
  }

  /// Internal: read state from single JSON key with one-time migration from old two-key format.
  static Future<Map<String, int>> _readState() async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString(_kCompositeKey);
    if (raw != null) {
      try {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        return {'v': j['v'] as int? ?? 0, 'c': j['c'] as int? ?? 0};
      } catch (_) {
        return {'v': 0, 'c': 0};
      }
    }
    // One-time migration from old two-key format
    final oldC = sp.getInt(_kPhotoCountKey) ?? 0;
    final oldV = sp.getInt(_kVersionKey) ?? 0;
    if (oldC > 0 || oldV > 0) {
      await sp.setString(_kCompositeKey, jsonEncode({'v': oldV, 'c': oldC}));
      await sp.remove(_kPhotoCountKey);
      await sp.remove(_kVersionKey);
    }
    return {'v': oldV, 'c': oldC};
  }

  /// 读取累计照片数（初始 0）。
  static Future<int> getPhotoCount() async {
    final state = await _readState();
    return state['c']!;
  }

  /// 读取已记录版本号（初始 0）。
  static Future<int> getVersion() async {
    final state = await _readState();
    return state['v']!;
  }

  /// 累加本轮处理的照片数。
  static Future<void> increment(int n) async {
    if (n <= 0) return;
    final sp = await SharedPreferences.getInstance();
    final state = await _readState();
    state['c'] = state['c']! + n;
    await sp.setString(_kCompositeKey, jsonEncode(state));
  }

  /// 判断是否需要全量重聚（OR 逻辑）：
  /// - 累计照片数 >= 阈值
  /// - 版本号 < 当前版本（升级触发）
  static Future<bool> shouldRecluster() async {
    final count = await getPhotoCount();
    final version = await getVersion();
    return count >= kReclusterThreshold || version < kCurrentVersion;
  }

  /// 标记重聚完成：清零计数器 + 写当前版本号。
  static Future<void> markReclusterDone() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_kCompositeKey, jsonEncode({'v': kCurrentVersion, 'c': 0}));
  }
}
