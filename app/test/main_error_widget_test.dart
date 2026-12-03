// fix-main-minors（2026-11-10）：ErrorWidget 作用域只覆盖启动窗口。
// 用纯函数双分支锁：启动前=启动失败页，启动后=框架默认错误块且不吞异常。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/main.dart';

void main() {
  FlutterErrorDetails details(Object exception) =>
      FlutterErrorDetails(exception: exception, library: 'main_error_widget_test');

  test('启动窗口内：构建失败返回启动失败页', () {
    final w = buildErrorWidget(details(StateError('startup blew up')),
        startupComplete: false);
    expect(w, isA<StartupFailureApp>());
    expect(w, isNot(isA<ErrorWidget>()));
  });

  test('启动完成后：返回框架默认 ErrorWidget，不是启动失败页', () {
    final w = buildErrorWidget(details(StateError('runtime blew up')),
        startupComplete: true);
    expect(w, isA<ErrorWidget>());
    expect(w, isNot(isA<StartupFailureApp>()));
  });

  test('启动完成后：ErrorWidget 携带原异常文本，不吞异常', () {
    final w = buildErrorWidget(details(StateError('unique runtime marker')),
        startupComplete: true) as ErrorWidget;
    expect(w.message, contains('unique runtime marker'));
  });
}
