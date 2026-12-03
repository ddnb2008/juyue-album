// juyue_album/test/features/events/event_vlm_name_sanitize_test.dart
/// VLM 返回名持久前校验测试（#39，2026-11-13）：模型输出是不可信文本，
/// 控制符/换行不得原样进持久层；空结果按失败处理。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';

void main() {
  test('正常名原样通过', () {
    expect(sanitizeVlmName('海边一日游'), '海边一日游');
    expect(sanitizeVlmName('  办公室日常  '), '办公室日常');
    expect(sanitizeVlmName(null), isNull);
    expect(sanitizeVlmName(''), isNull);
    expect(sanitizeVlmName('   '), isNull);
  });

  test('控制符/换行被剥成空格（防伪造记录结构）', () {
    expect(sanitizeVlmName('会议\n纪要'), '会议 纪要');
    expect(sanitizeVlmName('a\tb'), 'a b');
    expect(sanitizeVlmName('x\x00y'), 'x y');
    expect(sanitizeVlmName('注入\u001b[31m行'), '注入 [31m行');
    // 只含控制符 → 空结果按失败处理。
    expect(sanitizeVlmName('\n\t'), isNull);
  });
}
