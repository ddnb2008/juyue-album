/// 机器盖章文件名时间恢复（B5-1，2026-11-01）。
///
/// 与 events/density_segments.parseFilenameTs 的分工：那边带 30 天
/// 防谎言锚（挡改名冒充旧照），只服务事件推导；这边只认**机器盖章**
/// 模式（微信 wx_camera_/mmexport + 独立 13 位 epoch token + 相机
/// IMG_/Screenshot_ 日期型），直接信任，供 ingest/回填写
/// photo_meta.exif_time（timeSource='fnTs'）。两处正则刻意不共享：
/// 语义门不同（锚 vs 直信），共享会把锚语义漏进直信路径。
library;

import 'package:flutter/foundation.dart';
import '../../core/db/app_database.dart';
import '../../domain/photo_meta.dart';

final _epochMs = RegExp(r'(?:^|[^\d])(\d{13})(?=\.|$)');
final _imgDate = RegExp(r'^IMG_(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})\.');
final _shotDate = RegExp(r'^Screenshot_(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})\.');

/// 返回 epoch 毫秒；无命中/越界返回 null。年份窗 2001-01-01 ~ 2035-12-31
/// （本地时区）挡垃圾数字。13 位 token 界定（数据定稿，交叉复审 B1+
/// 控制器补测）：前=串首或**非数字**（`mmexport<epoch>` 的 t 前缀必须
/// 过——微信导出主力格式，prefix 锚成 `^|_` 会拒掉 145 张）；后=
/// **紧跟 `.` 扩展名或串尾**（`random_<epoch>_backup` 拒）。
int? trustedFilenameTimeMs(String fileName) {
  final m = _epochMs.firstMatch(fileName);
  if (m != null) {
    final v = int.parse(m.group(1)!);
    final min = DateTime(2001).millisecondsSinceEpoch;
    final max = DateTime(2036).millisecondsSinceEpoch;
    if (v >= min && v < max) return v;
    return null;
  }
  final d = _imgDate.firstMatch(fileName) ?? _shotDate.firstMatch(fileName);
  if (d != null) {
    final dt = DateTime(int.parse(d.group(1)!), int.parse(d.group(2)!),
        int.parse(d.group(3)!), int.parse(d.group(4)!), int.parse(d.group(5)!),
        int.parse(d.group(6)!));
    if (dt.year >= 2001 && dt.year <= 2035) {
      return dt.millisecondsSinceEpoch;
    }
  }
  return null;
}

/// 回填遍：mtime 行按可信文件名恢复真时间。幂等——已恢复行
/// timeSource='fnTs'（enum 口径）不再命中 mtime 过滤。每轮管线
/// 调用（契约 v18 式）。
int recoverFilenameTimes(AppDatabase db) {
  final metas = db.photoMeta.listAll(); // BEGIN 前读完快照
  var n = 0;
  db.db.execute('BEGIN');
  try {
    for (final m in metas) {
      if (m.timeSource != TimeSource.mtime) continue;
      if (m.fileName == null) continue;
      final ts = trustedFilenameTimeMs(m.fileName!);
      if (ts == null) continue;
      db.photoMeta.updateRecoveredTime(m.id, ts);
      n++;
    }
    db.db.execute('COMMIT');
  } catch (_) {
    db.db.execute('ROLLBACK');
    rethrow;
  }
  if (n > 0) {
    debugPrint('[fn-time-recovery] recovered=$n remain=${metas.length - n}');
  }
  return n;
}