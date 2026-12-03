import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reasoning_content 仅在 agent_client 合法丢弃点出现（P1-4 锚锁）', () async {
    // 扫描 lib/ 下所有 .dart 文件
    final libDir = Directory('lib');
    final files = libDir
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));

    var violations = <String>[];
    for (final f in files) {
      final content = await f.readAsString();
      final lines = content.split('\n');
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        // 排除注释行（// 或 /* */ 块注释单行）
        if (line.trim().startsWith('//')) continue;
        if (line.trim().startsWith('*')) continue;
        if (line.contains('reasoning_content') &&
            !line.trim().startsWith('//') &&
            !line.trim().startsWith('*')) {
          // 合法丢弃点：agent_client.dart（它是 sanctioned DISCARD 点，
          // 在 SseAccumulator.feed 或 finish 中读取 reasoning_content 以丢弃）
          // 注意：agent_client.dart 实际已验证无 reasoning_content 消费（GLM 走独立 thinking 字段）
          // 但如果未来有新增消费点，需在此处更新白名单
          if (!f.path.endsWith('agent_client.dart')) {
            violations.add('${f.path}:${i + 1}: $line');
          }
        }
      }
    }

    // 当前预期：无违规（agent_client.dart 已验证无 reasoning_content 消费）
    expect(violations, isEmpty,
        reason: 'reasoning_content 应恒丢弃，消费点需审查。'
            '白名单仅 agent_client.dart（sanctioned DISCARD 点）');
  });

  test('no_result_judge 无 reasoning_content fallback（P1-4 回归锁）', () async {
    final f = File('lib/data/llm/no_result_judge.dart');
    final content = await f.readAsString();
    expect(content, isNot(contains('reasoning_content')),
        reason: 'P1-4 已移除，不应出现 reasoning_content');
  });
}