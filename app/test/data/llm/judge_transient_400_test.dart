/// 判官通道瞬态 400 防护（network-lens F1 回归，2026-11-10）。
///
/// 缺陷：`_chat` 对 4xx 非 429 一律 rethrow，而文件头契约与
/// judgeIntentScore 文档都承诺「失败 fail-open」——MaaS 上游实证的两类
/// 400（2026-10-17 随机瞬态 "get feature error"、网关中文风控）任一命中
/// 就击穿整链，用户一次普通搜索直接落 SearchPhase.error。
///
/// 本文件锁两条：①签名 400 不 rethrow、走重试直到成功；②非签名 4xx 仍
/// 立即抛（真参数错误不该重试）——用尝试次数区分，不看返回值。
library;

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';

/// 可控 Dio 适配器：按脚本逐次返回 status/body，并记尝试次数。
class _Scripted implements HttpClientAdapter {
  _Scripted(this.script);
  final List<(int, String)> script;
  int attempts = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final i = attempts < script.length ? attempts : script.length - 1;
    attempts++;
    final (status, body) = script[i];
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioWith(_Scripted adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'));
  dio.httpClientAdapter = adapter;
  return dio;
}

String _okBody(String content) =>
    '{"choices":[{"message":{"content":"$content"}}]}';

void main() {
  test('签名 400（get feature error）不 rethrow，走重试直到成功', () async {
    final adapter = _Scripted([
      (400, '{"error":{"message":"get feature error: DynamicCache"}}'),
      (200, _okBody('50')),
    ]);
    final judge = NoResultJudge(apiKey: 'test-key', dio: _dioWith(adapter));

    final (score, _) = await judge.judgeIntentScore('雪山');

    expect(adapter.attempts, 2, reason: '签名 400 必须重试而不是击穿');
    expect(score, 50);
  });

  test('非签名 4xx 仍立即抛（真参数错误不重试）', () async {
    final adapter = _Scripted([
      (403, '{"error":{"message":"forbidden"}}'),
      (200, _okBody('50')),
    ]);
    final judge = NoResultJudge(apiKey: 'test-key', dio: _dioWith(adapter));

    await expectLater(
      judge.judgeIntentScore('雪山'),
      throwsA(isA<DioException>()),
    );
    expect(adapter.attempts, 1, reason: '403 不该重试');
  });
}
