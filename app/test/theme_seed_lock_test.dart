import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 种子色锁（2026-11-15-scanbar-ux T6）：AI 紫 #7C3AED → 暖石 #6E5F4B。
///
/// 源码契约（沿用 theme_error_freeze_test 的源码锁 idiom）：theme.dart
/// 的 seedColor 恰为新种子值，旧紫种子全库归零——防止紫 seed 复辟。
void main() {
  test('seedColor 源码锁：0xFF6E5F4B 在位、0xFF7C3AED 归零', () {
    final src = File('lib/app/theme.dart').readAsStringSync();
    expect(src.contains('seedColor: const Color(0xFF6E5F4B)'), isTrue,
        reason: 'theme.dart seedColor 应为暖石 0xFF6E5F4B');
    expect(src.contains('0xFF7C3AED'), isFalse,
        reason: '旧 AI 紫种子 0xFF7C3AED 不应残留在 theme.dart');
  });
}
