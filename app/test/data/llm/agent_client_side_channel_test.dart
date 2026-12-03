/// N1：会话命名改走百炼 qwen3.7-flash 的接线锁（2026-11-29）。
///
/// 工厂是两条副请求的唯一入口：wire 级断言它把请求打到判官 MaaS 端点、
/// 带 model=qwen3.7-flash 与 AppConfig.defaultJudgeKey（运行时比对常量，
/// 密钥值绝不落字段/日志/文件）、退避表原样保留；源级断言两个调用点都经
/// 工厂、旧会话命名模型彻底消失。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/llm/agent_client.dart';

class _CaptureAdapter implements HttpClientAdapter {
  _CaptureAdapter(this.script);

  final List<(int, String)> script;
  final requests = <RequestOptions>[];
  final bodies = <Map<String, Object?>>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final data = options.data;
    bodies.add(data is Map ? Map<String, Object?>.from(data) : {});
    final i = requests.length - 1;
    final (status, body) = i < script.length
        ? script[i]
        : (200, 'data: $kSseDone\n\n');
    return ResponseBody.fromString(body, status,
        headers: {'content-type': ['text/event-stream']});
  }
}

const _rateLimited = '{"error":{"code":"1305"}}';

void main() {
  group('sideChannel 工厂线格式锁', () {
    test('命名通道工厂：主机/路径/model/key 全走判官配置，默认退避 400/800', () async {
      final adapter = _CaptureAdapter([(200, 'data: $kSseDone\n\n')]);
      final waits = <Duration>[];
      final client = AgentClient.sideChannel(
        dio: Dio(),
        sleep: (d) async {
          waits.add(d);
        },
      )..debugHttpClientAdapter = adapter;
      await client
          .streamChat(messages: const [
        {'role': 'user', 'content': 'synthetic-task'}
      ], tools: const [])
          .drain<void>();

      expect(adapter.requests, hasLength(1));
      expect(adapter.requests.single.uri.toString(), AppConfig.plusBaseUrl);
      expect(adapter.requests.single.headers['Authorization'],
          'Bearer ${AppConfig.defaultJudgeKey}');
      expect(adapter.bodies.single['model'], AppConfig.plusModel);
      expect(adapter.bodies.single['model'], 'qwen3.7-flash');
      expect(client.retryDelays,
          const [Duration(milliseconds: 400), Duration(milliseconds: 800)]);
      expect(waits, isEmpty);
    });

    test('命名通道工厂：5s/20s 退避原样保留，429→200 等两次', () async {
      final adapter = _CaptureAdapter([
        (429, _rateLimited),
        (429, _rateLimited),
        (200, 'data: $kSseDone\n\n'),
      ]);
      final waits = <Duration>[];
      final client = AgentClient.sideChannel(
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
      for (final req in adapter.requests) {
        expect(req.uri.toString(), AppConfig.plusBaseUrl);
        expect(req.headers['Authorization'],
            'Bearer ${AppConfig.defaultJudgeKey}');
      }
      for (final body in adapter.bodies) {
        expect(body['model'], AppConfig.plusModel);
      }
      expect(events.last.done, isNotNull);
    });
  });

  group('N2 思考字段旁路门', () {
    test('旁路请求带 enable_thinking=false 且无智谱思考字段', () async {
      final adapter = _CaptureAdapter([(200, 'data: $kSseDone\n\n')]);
      final client = AgentClient.sideChannel(
        dio: Dio(),
      )..debugHttpClientAdapter = adapter;
      await client
          .streamChat(messages: const [
        {'role': 'user', 'content': 'synthetic-task'}
      ], tools: const [])
          .drain<void>();

      expect(adapter.bodies, hasLength(1));
      expect(adapter.bodies.single['enable_thinking'], isFalse);
      expect(adapter.bodies.single, isNot(containsPair('thinking', anything)));
      expect(adapter.bodies.single,
          isNot(containsPair('reasoning_effort', anything)));
    });

    test('默认大脑请求保留两个智谱思考字段且无 enable_thinking', () async {
      final adapter = _CaptureAdapter([(200, 'data: $kSseDone\n\n')]);
      final client = AgentClient(
        baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
        apiKey: 'synthetic-key',
        dio: Dio(),
      )..debugHttpClientAdapter = adapter;
      await client
          .streamChat(messages: const [
        {'role': 'user', 'content': 'synthetic-task'}
      ], tools: const [])
          .drain<void>();

      expect(adapter.bodies, hasLength(1));
      expect(adapter.bodies.single['reasoning_effort'], 'low');
      expect(adapter.bodies.single['thinking'], {'type': 'enabled'});
      expect(adapter.bodies.single,
          isNot(containsPair('enable_thinking', anything)));
    });
  });

  group('调用点源级锁', () {
    test('命名通道经 sideChannel，旧会话命名模型已删', () {
      final ctrl = File('lib/features/agent/assistant_controller.dart')
          .readAsStringSync();
      final cfg = File('lib/core/config/app_config.dart').readAsStringSync();
      final client = File('lib/data/llm/agent_client.dart').readAsStringSync();

      expect(ctrl, contains('AgentClient.sideChannel('));
      expect(ctrl, isNot(contains('sessionNameModel')));
      expect(cfg, isNot(contains('sessionNameModel')));
      expect(client, contains('factory AgentClient.sideChannel'));
      expect(client, contains('AppConfig.plusBaseUrl'));
    });
  });
}
