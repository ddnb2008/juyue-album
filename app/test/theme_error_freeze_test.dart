import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/app/theme.dart';

/// errorM3（2026-11-14-b1-minifix T1）：dynamic_color 依赖移除后的 error 族冻结锁。
///
/// 两块判别：
/// 1. 8 个 error 族字面值（2026-11-14 探针取自 dynamic_color-1.9.0
///    harmonize 输出，与 T32 dump 逐位一致）在 buildAppTheme 的 light/dark
///    两态均精确生效——删依赖不删观感；
/// 2. 源码契约：theme.dart 不再含 harmonized( 调用（依赖已删，防复辟）。
void main() {
  test('error 族 8 字面值冻结：light 态逐位一致', () {
    final scheme = buildAppTheme(Brightness.light).colorScheme;
    expect(scheme.error, const Color(0xffbb0947));
    expect(scheme.onError, const Color(0xffffffff));
    expect(scheme.errorContainer, const Color(0xfffddade));
    expect(scheme.onErrorContainer, const Color(0xff910034));
  });

  test('error 族 8 字面值冻结：dark 态逐位一致', () {
    final scheme = buildAppTheme(Brightness.dark).colorScheme;
    expect(scheme.error, const Color(0xfffcb4bd));
    expect(scheme.onError, const Color(0xff670023));
    expect(scheme.errorContainer, const Color(0xff910034));
    expect(scheme.onErrorContainer, const Color(0xfffddade));
  });

  test('error 族 8 字面值冻结：缺省调用（null→light）同锁', () {
    final scheme = buildAppTheme().colorScheme;
    expect(scheme.error, const Color(0xffbb0947));
    expect(scheme.onError, const Color(0xffffffff));
    expect(scheme.errorContainer, const Color(0xfffddade));
    expect(scheme.onErrorContainer, const Color(0xff910034));
  });

  test('harmonized( 源码契约：theme.dart 零命中（errorM3）', () {
    final src = File('lib/app/theme.dart').readAsStringSync();
    expect(src.contains('harmonized('), isFalse,
        reason: 'theme.dart 仍含 harmonized( 调用——dynamic_color 已移除，'
            'error 族冻结字面值不得回退为 harmonize 运行时调用');
  });
}
