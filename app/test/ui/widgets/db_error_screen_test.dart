/// E25：资料库打开失败兜底屏契约。
/// detail 展示门 = kDebugMode（运行时不可翻转），由读代码保证：
/// 本测试跑在 debug 模式，覆盖「detail==null 不渲染」与「detail!=null 渲染」
/// 两半；release 不渲染由 db_error_screen.dart 的 `kDebugMode` 条件保证。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/widgets/db_error_screen.dart';

void main() {
  testWidgets('渲染中文文案 + 重试钮，点击触发一次回调', (tester) async {
    var retries = 0;
    await tester.pumpWidget(MaterialApp(
      home: DbErrorScreen(onRetry: () => retries++),
    ));

    expect(find.text('资料库打不开'), findsOneWidget);
    expect(
      find.text('资料库文件可能已损坏、被其他进程占用，或设备存储空间不足。请先确认存储空间充足后重试；如果反复出现，可联系支持。'),
      findsOneWidget,
    );
    expect(find.text('重试'), findsOneWidget);
    expect(find.byType(SelectableText), findsNothing,
        reason: 'detail 为空时不得渲染技术细节');

    await tester.tap(find.text('重试'));
    await tester.tap(find.text('重试').first);
    expect(retries, 2, reason: '每次点击各触发一次回调');
  });

  testWidgets('debug 模式下 detail 以 SelectableText 渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: DbErrorScreen(
        onRetry: _noOp,
        detail: 'DatabaseOpenException: 迁移失败',
      ),
    ));

    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.text('DatabaseOpenException: 迁移失败'), findsOneWidget);
  });
}

void _noOp() {}
