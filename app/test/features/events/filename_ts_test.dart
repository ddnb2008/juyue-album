/// B6 文件名时间戳单测（P0 filename_ts.py 自检四例同款移植）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/events/filename_ts.dart';

void main() {
  test('① md5 假时间戳拒收（mtime 偏差护栏）', () {
    final r = parseFilenameTs(
      'ded7278155ff31b8141558238665f6145033.jpg',
      DateTime(2026, 8, 27),
      true, // 媒介门以 isSaved 表达；此例媒介为 saved→门开
    );
    // 注：mtime 偏差护栏独立成立（解出 2014 vs mtime 2026）——若保存
    // 媒介命中同一 md5 名，mtime 护栏必须独立拦下。
    expect(r.accepted, isFalse);
    expect(r.reason, contains('mtime_deviation'));
  });

  test('② 微信截图 ymd_hms 采信（差 7 分钟）', () {
    final r = parseFilenameTs(
      '微信图片_20260827211613_104_48.jpg',
      DateTime(2026, 8, 27, 21, 23),
      true,
    );
    expect(r.accepted, isTrue);
    expect(r.pattern, 'ymd_hms');
    expect(r.time, DateTime(2026, 8, 27, 21, 16, 13));
  });

  test('③ test_camera_rejected：camera 媒介门拒收', () {
    final r = parseFilenameTs(
      '扫描全能王 2026-04-13 20.25_1.jpg',
      DateTime(2026, 4, 13, 20, 26),
      false, // camera：有 EXIF 无需侧门（契约§四媒介门）
    );
    expect(r.accepted, isFalse);
    expect(r.reason, contains('category_gate'));
  });

  test('④ dash_dot 在保存媒介可解', () {
    final r = parseFilenameTs(
      '扫描全能王 2026-04-13 20.25_1.jpg',
      DateTime(2026, 4, 13, 20, 26),
      true,
    );
    expect(r.accepted, isTrue);
    expect(r.pattern, 'dash_dot');
  });

  test('unix10 命中（QQ 保存图）', () {
    // 1788220800 = 2026-09-01T00:00Z（本地时区偏差内）。
    final r = parseFilenameTs(
      'IMG_1788220800.jpg',
      DateTime(2026, 9, 1),
      true,
    );
    expect(r.accepted, isTrue);
    expect(r.pattern, 'unix10');
  });
}
