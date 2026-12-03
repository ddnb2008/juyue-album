/// P6-TIMING：意图打分耗时日志（仅调试包），查询原文绝不入日志。
library;


import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';

class _JudgeAdapter implements HttpClientAdapter {
  _JudgeAdapter(this.body);
  final String body;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    return ResponseBody.fromString(body, 200,
        headers: {'content-type': ['application/json']});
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

  test('judgeIntentScore 打印 [intent-judge] ms=<整数>，不含查询原文', () async {
    const querySentinel = 'synthetic-only-query';
    final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'))
      ..httpClientAdapter = _JudgeAdapter(
          '{"choices":[{"message":{"content":"42"}}]}');
    final judge = NoResultJudge(apiKey: 'synthetic-key', dio: dio);

    final (score, _) = await judge.judgeIntentScore(querySentinel);
    expect(score, 42);

    final lines = logs.where((l) => l.startsWith('[intent-judge] ms=')).toList();
    expect(lines, hasLength(1));
    expect(RegExp(r'^\[intent-judge\] ms=\d+$').hasMatch(lines.single), isTrue);
    expect(lines.single, isNot(contains(querySentinel)));
  });
}
