import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/llm/agent_client.dart';

void main() {
  group('sseDataLines', () {
    test('跨 chunk 截断拼接 + [DONE]', () async {
      final lines = await sseDataLines(Stream.fromIterable([
        utf8.encode('data: {"a":1'),
        utf8.encode('}\r\ndata: [DONE]\n'),
      ])).toList();
      expect(lines, ['{"a":1}', '[DONE]']);
    });

    test('忽略非 data 行', () async {
      final lines = await sseDataLines(Stream.fromIterable([
        utf8.encode(': keep-alive\ndata: {"b":2}\n\n'),
      ])).toList();
      expect(lines, ['{"b":2}']);
    });

    test('无换行巨帧超 4MB 抛异常（A15/T14）', () async {
      final giant = List.filled(kSseBufCap + 1, 0x41); // 'A' × 4MB+1，无换行
      await expectLater(sseDataLines(Stream.value(giant)),
          emitsError(isA<AgentApiException>()));
    });
  });

  group('SseAccumulator', () {
    test('content 增量拼接，finish 产出完成', () {
      final acc = SseAccumulator();
      expect(acc.feed(_sse(content: '你'))!.contentDelta, '你');
      expect(acc.feed(_sse(content: '好'))!.contentDelta, '好');
      final done = acc.finish();
      expect(done.content, '你好');
      expect(done.toolCalls, isEmpty);
    });

    test('tool_calls 跨增量碎片拼装（id/name 分片到达）', () {
      final acc = SseAccumulator();
      acc.feed(_sse(toolCalls: [
        {'index': 0, 'id': 'c1', 'function': {'name': 'view_photos', 'arguments': '{"photo_ids":["'}}
      ]));
      acc.feed(_sse(toolCalls: [
        {'index': 0, 'function': {'arguments': 'p1"]}'}}
      ]));
      final done = acc.finish();
      expect(done.toolCalls.single.id, 'c1');
      expect(done.toolCalls.single.name, 'view_photos');
      expect(done.toolCalls.single.arguments, '{"photo_ids":["p1"]}');
    });

    test('同帧 content + tool_calls 不丢 tool_calls（I1 回归）', () {
      final acc = SseAccumulator();
      final frame = _sse(
        content: '好的，我来帮你查',
        toolCalls: [
          {'index': 0, 'id': 'c1', 'function': {'name': 'query_photos', 'arguments': '{"domain":"photo"}'}}
        ],
      );
      final ev = acc.feed(frame);
      expect(ev, isNotNull);
      expect(ev!.contentDelta, '好的，我来帮你查');
      final done = acc.finish();
      expect(done.toolCalls, hasLength(1));
      expect(done.toolCalls.single.id, 'c1');
      expect(done.toolCalls.single.name, 'query_photos');
    });

    test('reasoning_content 增量不产出事件（丢弃）', () {
      final acc = SseAccumulator();
      expect(
          acc.feed('{"choices":[{"delta":{"reasoning_content":"思考中"}}]}'),
          isNull);
      expect(acc.finish().content, '');
    });

    test('error 帧抛 AgentApiException', () {
      final acc = SseAccumulator();
      expect(() => acc.feed('{"error":{"message":"rate limit","code":"1302"}}'),
          throwsA(isA<AgentApiException>()));
    });
  });

  group('wire 工厂', () {
    test('userWithImages 生成 content 数组块', () {
      final m = userWithImages('看这些', ['data:image/jpeg;base64,AAA']);
      expect(m['role'], 'user');
      final parts = m['content'] as List;
      expect(parts[0], {'type': 'text', 'text': '看这些'});
      expect(parts[1], {
        'type': 'image_url',
        'image_url': {'url': 'data:image/jpeg;base64,AAA'}
      });
    });

    test('assistantMsg 带空 toolCalls 时不写 tool_calls 键', () {
      expect(assistantMsg('答', const []).containsKey('tool_calls'), isFalse);
      final m = assistantMsg(null, [
        {'id': 'c1', 'type': 'function', 'function': {'name': 'f', 'arguments': '{}'}}
      ]);
      expect(m['content'], '');
      expect((m['tool_calls'] as List).single['id'], 'c1');
    });
  });

  group('断网守卫 AgentNetworkTimeout', () {
    test('连接悬挂 connectGuard 内转 AgentNetworkTimeout 且不重试', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final conns = <Socket>[];
      final sub = server.listen(conns.add); // 接受连接但永不响应
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 60),
      ));
      var posts = 0;
      dio.interceptors.add(InterceptorsWrapper(
          onRequest: (o, h) {
        posts++;
        h.next(o);
      }));
      final client = AgentClient(
        baseUrl: 'http://127.0.0.1:${server.port}/v4/chat/completions',
        apiKey: 'test-key',
        dio: dio,
        connectGuard: const Duration(milliseconds: 300),
      );
      await expectLater(
        client.streamChat(messages: const [
          {'role': 'user', 'content': 'hi'}
        ], tools: const []),
        emitsError(isA<AgentNetworkTimeout>()),
      );
      expect(posts, 1, reason: '守卫异常不是 DioException，不进重试循环');
      await sub.cancel();
      for (final s in conns) {
        s.destroy();
      }
      await server.close();
    }, timeout: const Timeout(Duration(seconds: 15)));
  });

  group('tool_call 空串 ID（P1-6）', () {
    test('空串 ID 的 tool_call 被过滤不产出', () {
      final acc = SseAccumulator();
      // 模拟增量帧：id 为空串
      acc.feed(_sse(toolCalls: [
        {'index': 0, 'id': '', 'function': {'name': 'test', 'arguments': '{}'}}
      ]));
      final done = acc.finish();
      // 空串 ID 应被过滤，不产出 tool_call
      expect(done.toolCalls, isEmpty);
    });

    test('有效 ID 的 tool_call 正常产出', () {
      final acc = SseAccumulator();
      acc.feed(_sse(toolCalls: [
        {'index': 0, 'id': 'call_123', 'function': {'name': 'test', 'arguments': '{"a":1}'}}
      ]));
      final done = acc.finish();
      expect(done.toolCalls, hasLength(1));
      expect(done.toolCalls.single.id, 'call_123');
      expect(done.toolCalls.single.name, 'test');
      expect(done.toolCalls.single.arguments, '{"a":1}');
    });

    test('混合空串与有效 ID 仅产出有效', () {
      final acc = SseAccumulator();
      acc.feed(_sse(toolCalls: [
        {'index': 0, 'id': '', 'function': {'name': 'bad', 'arguments': '{}'}},
        {'index': 1, 'id': 'call_good', 'function': {'name': 'good', 'arguments': '{}'}},
      ]));
      final done = acc.finish();
      expect(done.toolCalls, hasLength(1));
      expect(done.toolCalls.single.id, 'call_good');
    });
  });

  group('空 tools 请求体省键（T26/拍板②）', () {
    test('tools 为空时不写 tools/tool_choice 键；非空时在位', () async {
      final bodies = <Map<String, Object?>>[];
      final dio = Dio()..httpClientAdapter = _BodyRecorder(bodies);
      final client = AgentClient(
        baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
        apiKey: 'k',
        dio: dio,
        connectGuard: const Duration(seconds: 1),
      );
      // 空 tools：省键
      await client.streamChat(messages: const [
        {'role': 'user', 'content': 'hi'}
      ], tools: const []).drain<void>();
      final emptyBody = bodies.single;
      expect(emptyBody.containsKey('tools'), isFalse);
      expect(emptyBody.containsKey('tool_choice'), isFalse);
      expect(emptyBody['model'], AppConfig.agentModel);
      // 非空 tools：两键在位
      await client.streamChat(messages: const [
        {'role': 'user', 'content': 'hi'}
      ], tools: const [
        {'type': 'function', 'function': {'name': 'f'}}
      ]).drain<void>();
      final fullBody = bodies.last;
      expect(fullBody['tools'], isA<List>());
      expect(fullBody['tool_choice'], 'auto');
    });
  });

  group('SSE 流整体超时保护（P1-7）', () {
    test('SSE 流整体超时触发且已累积内容存活', () async {
      // 单元测试：直接测试 sseDataLines + timeout 组合
      final controller = StreamController<List<int>>();
      final acc = SseAccumulator();

      // 模拟缓慢流：先快速发一部分内容，然后悬挂
      controller.add(utf8.encode('data: {"choices":[{"delta":{"content":"已累积"}}]}\n'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // 设置短超时（100ms），然后发送悬挂流
      // 使用 StreamController 创建可控制的流
      var timeoutFired = false;
      final stream = sseDataLines(controller.stream).timeout(
        const Duration(milliseconds: 100),
        onTimeout: (sink) {
          timeoutFired = true;
          sink.add(kSseDone);
          sink.close();
          // 同时关闭底层 controller 以确保流能结束
          controller.close();
        },
      );

      final events = <AgentStreamEvent>[];
      AgentCompletion? done;
      await for (final line in stream) {
        if (line == kSseDone) {
          done = acc.finish();
        } else {
          final ev = acc.feed(line);
          if (ev != null) events.add(ev);
        }
      }

      // 验证：超时触发后，已累积内容仍可通过 finish() 取回
      expect(timeoutFired, isTrue);
      expect(events.length, greaterThanOrEqualTo(1));
      expect(events.first.contentDelta, '已累积');
      expect(done, isNotNull);
      expect(done!.content, '已累积'); // finish() 恒返全量累积
    }, timeout: const Timeout(Duration(seconds: 10)));
  });
}

/// 记录请求体后回一个空 SSE 流（无 [DONE] → 自然结束兜底完成）。
class _BodyRecorder implements HttpClientAdapter {
  _BodyRecorder(this.bodies);
  final List<Map<String, Object?>> bodies;
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    bodies.add((options.data as Map).cast<String, Object?>());
    return ResponseBody.fromString('', 200,
        headers: {'content-type': ['text/event-stream']});
  }
}

String _sse({String? content, List<Map<String, Object?>>? toolCalls}) {
  final delta = <String, Object?>{};
  if (content != null) delta['content'] = content;
  if (toolCalls != null) delta['tool_calls'] = toolCalls;
  return jsonEncode({
    'choices': [
      {'delta': delta}
    ]
  });
}
