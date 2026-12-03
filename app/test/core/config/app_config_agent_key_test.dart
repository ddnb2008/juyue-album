/// Q3 调试包测试 key 接线锁：纯选择函数 + agent_client 唯一入口。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';

void main() {
  const prodKey = 'prod-key';
  const debugKey = 'debug-key';

  test('debug 且测试 key 非空→测试 key', () {
    expect(
      AppConfig.selectAgentApiKey(
        debug: true,
        debugKey: debugKey,
        prodKey: prodKey,
      ),
      debugKey,
    );
  });

  test('debug 且测试 key 为空串→生产 key', () {
    expect(
      AppConfig.selectAgentApiKey(
        debug: true,
        debugKey: '',
        prodKey: prodKey,
      ),
      prodKey,
    );
  });

  test('release（debug=false）且测试 key 非空→生产 key', () {
    expect(
      AppConfig.selectAgentApiKey(
        debug: false,
        debugKey: debugKey,
        prodKey: prodKey,
      ),
      prodKey,
    );
  });

  test('空白测试 key 视为空→生产 key', () {
    expect(
      AppConfig.selectAgentApiKey(
        debug: true,
        debugKey: '   ',
        prodKey: prodKey,
      ),
      prodKey,
    );
  });

  test('agent_client 默认 key 只走 AppConfig，不再直引 AppSecrets.zhipuKey', () {
    final src = File('lib/data/llm/agent_client.dart').readAsStringSync();
    expect(src, contains('AppConfig.agentApiKey'));
    expect(src, isNot(contains('AppSecrets.zhipuKey')));
  });

  test('app_secrets_example 声明调试包专用 zhipuKeyDebug', () {
    final src =
        File('lib/core/config/app_secrets_example.dart').readAsStringSync();
    expect(src, contains('zhipuKeyDebug'));
  });
}
