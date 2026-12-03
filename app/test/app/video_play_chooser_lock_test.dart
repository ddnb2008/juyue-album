/// m7（安全批次 2 S10）：视频播放走系统选择器——源码锁。
///
/// MainActivity.kt `app/video_player` 通道的 playVideo 分支此前直接
/// `startActivity(view)`（跳默认播放器，来路不明的 App 可抢走打开权）；
/// 现走 `Intent.createChooser`，由用户选播放器。写法同
/// debug_cmd_two_layer_lock_test.dart（相对路径读源文件）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _kotlinPath =
    'android/app/src/main/kotlin/com/ddnb2008/juyue/MainActivity.kt';

void main() {
  test('m7：playVideo 走系统选择器（源码锁）', () {
    final src = File(_kotlinPath).readAsStringSync();
    final start = src.indexOf('"app/video_player"');
    expect(start, greaterThanOrEqualTo(0), reason: 'MainActivity.kt 须有视频通道');
    final end = src.indexOf('result.success(true)', start);
    expect(end, greaterThan(start));
    final block = src.substring(start, end);
    expect(block, contains('Intent.createChooser(view, "播放视频")'));
    expect(RegExp(r'startActivity\(view\)').allMatches(block), isEmpty,
        reason: '不得再直接 startActivity(view)');
  });
}
