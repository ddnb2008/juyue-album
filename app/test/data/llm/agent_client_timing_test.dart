/// P6-TIMING：主模型请求与流式首事件/结束的耗时日志（仅调试包）。
/// 只断言前缀与整数字段：请求体字节数只出数值，绝不回显内容/凭据。
library;

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/agent_client.dart';

class _TimingAdapter implements HttpClientAdapter {
  final List<String> chunks;
  final requests = <RequestOptions>[];

  _TimingAdapter(this.chunks);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final stream = Stream<Uint8List>.fromIterable(
        chunks.map((s) => Uint8List.fromList(utf8.encode(s))));
    return ResponseBody(stream, 200,
        headers: {'content-type': ['text/event-stream']});
  }
}

void main() {
  final logs = <String>[];
  DebugPrintCallback? original;
  setUp(() {
    logs.clear();
    original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
  });
  tearDown(() {
    if (original != null) debugPrint = original!;
  });

  Future<void> drive(List<String> chunks) async {
    final adapter = _TimingAdapter(chunks);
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
  }

  test('POST 后打印请求体字节数（只有数值，不回显内容）', () async {
    await drive(['data: $kSseDone\n\n']);

    final sizeLines = logs.where((l) => l.startsWith('[agent-http] POST bytes=')).toList();
    expect(sizeLines, hasLength(1), reason: 'POST 字节数行恰好一条');
    final m = RegExp(r'^\[agent-http\] POST bytes=(\d+)$').firstMatch(sizeLines.single);
    expect(m, isNotNull, reason: '格式=[agent-http] POST bytes=<整数>');
    final n = int.parse(m!.group(1)!);
    expect(n, greaterThan(0));
    expect(sizeLines.single, isNot(contains('synthetic-task')));
    expect(logs.where((l) => l.startsWith('[agent-http] POST model=')), hasLength(1));
  });

  test('首事件与流自然结束各打印一条耗时行（整数毫秒）', () async {
    await drive([
      'data: {"choices":[{"delta":{"content":"a"}}]}\n\n',
      'data: {"choices":[{"delta":{"content":"b"}}]}\n\n',
      '\n',
    ]);

    final first = logs.where((l) => l.startsWith('[agent-http] first-event ms=')).toList();
    final end = logs.where((l) => l.startsWith('[agent-http] stream-end ms=')).toList();
    expect(first, hasLength(1), reason: '首事件只记一次');
    expect(end, hasLength(1), reason: '自然结束路径记一次');
    expect(RegExp(r'^\[agent-http\] first-event ms=\d+$').hasMatch(first.single), isTrue);
    expect(RegExp(r'^\[agent-http\] stream-end ms=\d+$').hasMatch(end.single), isTrue);
  });

  test('[DONE] 兜底路径同样打印 stream-end', () async {
    await drive(['data: $kSseDone\n\n']);

    final end = logs.where((l) => l.startsWith('[agent-http] stream-end ms=')).toList();
    expect(end, hasLength(1));
    expect(RegExp(r'^\[agent-http\] stream-end ms=\d+$').hasMatch(end.single), isTrue);
  });
}
