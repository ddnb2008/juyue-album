// B1 批源码契约锁：助手「编辑消息」对话框发送钮空值禁用接线
// （与 classify 重命名分组对话框同款 ValueListenableBuilder 模式；
// 行为面由 classify_page_fixes_test 的同模式对话框测试覆盖）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('assistant_page 编辑消息发送钮空值禁用接线（ValueListenableBuilder）',
      () {
    final src = File('lib/ui/pages/assistant_page.dart').readAsStringSync();
    expect(src.contains('ValueListenableBuilder<TextEditingValue>'), isTrue,
        reason: '编辑消息对话框发送钮应实时监听输入、空值禁用');
  });
}
