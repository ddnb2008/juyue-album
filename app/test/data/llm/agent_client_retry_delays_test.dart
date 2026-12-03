// F3：命名通道延后首发+放长退避——retryDelays 可注入，测试不真睡。
// 所有请求经真实 Dio + debugHttpClientAdapter，只替换等待函数。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/agent_client.dart';

const _rateLimitedBody = '{"error":{"code":"1305"}}';
const _quotaBody = '{"error":{"code":"1113"}}';

/// 按请求序号给状态/body；超过序列则 200 + [DONE] 帧。
class _ScriptedAdapter implements HttpClientAdapter {
  _ScriptedAdapter(this.responses);
  final List<(int, String)> responses;
  final requests = <RequestOptions>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final i = requests.length;
    requests.add(options);
    if (i < responses.length) {
      final (status, body) = responses[i];
      return ResponseBody.fromString(body, status,
          headers: {'content-type': ['application/json']});
    }
    return ResponseBody.fromString('data: $kSseDone\n\n', 200,
        headers: {'content-type': ['text/event-stream']});
  }
}

void main() {
  test('F3: 双段退避 429→429→200 第三次成功，两次等待等于配置值', () async {
    final adapter = _ScriptedAdapter([
      (429, _rateLimitedBody),
      (429, _rateLimitedBody),
      (200, 'data: $kSseDone\n\n'),
    ]);
    final waits = <Duration>[];
    final client = AgentClient(
      baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
      apiKey: 'synthetic-key',
      dio: Dio(),
      retryDelays: const [Duration(seconds: 5), Duration(seconds: 20)],
      sleep: (d) async {
        waits.add(d);
      },
    )..debugHttpClientAdapter = adapter;
    final events = await client
        .streamChat(messages: const [
      {'role': 'user', 'content': 'synthetic-task'}
    ], tools: const [])
        .toList();
    expect(adapter.requests, hasLength(3));
    expect(waits, const [Duration(seconds: 5), Duration(seconds: 20)]);
    expect(events.last.done, isNotNull);
  });

  test('F3: 默认退避首段 400ms，末次仍抛', () async {
    final adapter = _ScriptedAdapter([
      (429, _rateLimitedBody),
      (429, _rateLimitedBody),
      (429, _rateLimitedBody),
    ]);
    final waits = <Duration>[];
    final client = AgentClient(
      baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
      apiKey: 'synthetic-key',
      dio: Dio(),
      sleep: (d) async {
        waits.add(d);
      },
    )..debugHttpClientAdapter = adapter;
    await expectLater(
      client
          .streamChat(messages: const [
        {'role': 'user', 'content': 'synthetic-task'}
      ], tools: const [])
          .drain<void>(),
      throwsA(isA<AgentApiException>()),
    );
    expect(adapter.requests, hasLength(3));
    expect(waits, const [Duration(milliseconds: 400), Duration(milliseconds: 800)]);
  });

  test('F3: 自定义退避下 1113 仍零重试零等待', () async {
    final adapter = _ScriptedAdapter([(429, _quotaBody)]);
    final waits = <Duration>[];
    final client = AgentClient(
      baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
      apiKey: 'synthetic-key',
      dio: Dio(),
      retryDelays: const [Duration(seconds: 5), Duration(seconds: 20)],
      sleep: (d) async {
        waits.add(d);
      },
    )..debugHttpClientAdapter = adapter;
    await expectLater(
      client
          .streamChat(messages: const [
        {'role': 'user', 'content': 'synthetic-task'}
      ], tools: const [])
          .drain<void>(),
      throwsA(isA<AgentApiException>()
          .having((e) => e.errorCode, 'errorCode', '1113')),
    );
    expect(adapter.requests, hasLength(1));
    expect(waits, isEmpty);
  });
}
