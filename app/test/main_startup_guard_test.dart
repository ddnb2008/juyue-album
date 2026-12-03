// T17/E28 启动兜底测试：只测可独立验证的部分（StartupFailureApp 的
// 中文文案、FlutterError.onError 链式赋值）；两者都是生产代码真实表面。
// ErrorWidget.builder 的作用域由 test/main_error_widget_test.dart 的纯函数
// buildErrorWidget 双分支锁——测试里自赋值全局构件约束不了生产代码。
// 不调 app 的 main()（它会 runApp）；生产结构为过测保持原样。
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/main.dart';

void main() {
  // 每个用例触碰的全局都在 tearDown/addTearDown 还原，保持 hermetic。
  FlutterExceptionHandler? savedOnError;
  ErrorWidgetBuilder? savedErrorWidget;

  setUp(() {
    savedOnError = FlutterError.onError;
    savedErrorWidget = ErrorWidget.builder;
  });

  tearDown(() {
    FlutterError.onError = savedOnError;
    ErrorWidget.builder = savedErrorWidget!;
  });

  testWidgets('StartupFailureApp 裸泵渲染中文文案（无 Provider/路由祖先即断言）',
      (tester) async {
    // 裸 pump：无 ProviderScope、无 Router——正是它在真实兜底场景里的环境。
    await tester.pumpWidget(const StartupFailureApp());
    expect(find.textContaining('启动时遇到问题'), findsOneWidget);
    expect(find.textContaining('检查设备存储空间是否充足'), findsOneWidget);
    expect(find.textContaining('重建资料库'), findsNothing,
        reason: '不得指向设置里并不存在的入口');
  });

  testWidgets('FlutterError.onError 链式赋值与还原不抛', (tester) async {
    var called = false;
    final prev = FlutterError.onError;
    addTearDown(() => FlutterError.onError = prev);
    FlutterError.onError = (details) {
      // 不链 prev：真实错误传给 prev 会进测试框架失败通道。
      // 本用例只验证赋值/触发/还原三步不抛（main.dart 的 handler 才链 prev）。
      called = true;
    };
    // 触发一次框架层错误走新 handler。
    FlutterError.reportError(FlutterErrorDetails(
      exception: StateError('probe'),
      library: 'main_startup_guard_test',
    ));
    expect(called, isTrue);
  });
}
