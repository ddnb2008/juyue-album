// review-fix-1/L2：结构化异常层断言（不含用户可见气泡文案，归 L3/L4）。
// 所有测试用 debugHttpClientAdapter 驱动真实 streamChat + 真 Dio 错误链；
// 假 token/域名样字串仅作泄漏哨兵，非真实凭据。
library;

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/agent_client.dart';

const _sentinel = 'synthetic-secret-host-token-value';
const _filterBody = '{"error":{"code":1301,"message":"$_sentinel 不安全 敏感内容"}}';
const _quotaSentinel = 'SENTINEL_QUOTA_BODY_DO_NOT_LOG_OR_EMIT';
const _quotaBody = '{"error":{"code":"1113","message":"$_quotaSentinel"}}';

/// 返回固定状态/body 的假适配器；始终经真实 Dio 链和 Options 发请求。
class _StatusAdapter implements HttpClientAdapter {
  _StatusAdapter(this.status, this.body);
  final int status;
  final String body;
  final requests = <RequestOptions>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    return ResponseBody.fromString(body, status,
        headers: {'content-type': ['application/json']});
  }
}

Future<AgentApiException> _drive(_StatusAdapter adapter) async {
  final client = AgentClient(
    baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
    apiKey: 'synthetic-key',
    dio: Dio(),
  )..debugHttpClientAdapter = adapter;
  try {
    await client
        .streamChat(messages: const [
      {'role': 'user', 'content': 'synthetic-task'}
    ], tools: const [])
        .drain<void>();
    fail('expected AgentApiException');
  } on AgentApiException catch (e) {
    return e;
  }
}

/// 挂住 POST 直到 cancelFuture 触发；锁住「取消不重试」。
class _HangingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final started = Completer<void>();

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    if (!started.isCompleted) started.complete();
    final cancel = cancelFuture ?? Future<void>.delayed(const Duration(seconds: 5));
    await cancel;
    throw DioException(requestOptions: options, type: DioExceptionType.cancel);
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

  Future<AgentApiException> err(int status, String body) =>
      _drive(_StatusAdapter(status, body));

  test('1. 带签名 400 → CONTENT_FILTER，零 body/token 泄漏', () async {
    final e = await err(400, _filterBody);
    expect(e.statusCode, 400);
    expect(e.errorCode, 'CONTENT_FILTER');
    expect(e.message, '请求失败');
    expect(e.toString(), 'AgentApiException: 请求失败');
    final all = '${e.message}${e.errorCode}${e.toString()}${logs.join()}';
    for (final needle in [_sentinel, '1301', '不安全', '敏感内容']) {
      expect(all.contains(needle), isFalse, reason: 'zero leak: $needle');
    }
    expect(logs.join(), contains('body=truncated,not-read'));
  });

  test('2. 无签名 400 → BAD_RESPONSE，body 不进字段/日志', () async {
    final e = await err(400, '{"error":{"code":"XYZ"}}');
    expect(e.statusCode, 400);
    expect(e.errorCode, 'BAD_RESPONSE');
    expect(e.toString(), 'AgentApiException: 请求失败');
    expect(logs.join(), isNot(contains('"error"')));
  });

  test('3. 429 → statusCode=429，errorCode=BAD_RESPONSE（状态分类走 statusCode）', () async {
    final e = await err(429, '{}');
    expect(e.statusCode, 429);
    expect(e.errorCode, 'BAD_RESPONSE');
  });

  test('4. 401/403 → statusCode 原样，不把正文带进异常', () async {
    for (final status in [401, 403]) {
      final e = await err(status, '$_sentinel invalid bearer token');
      expect(e.statusCode, status);
      expect(e.errorCode, 'BAD_RESPONSE');
      expect('${e.message}${e.errorCode}${e.toString()}',
          isNot(contains(_sentinel)));
    }
  });

  test('5. SSE error code 白名单：1301→CONTENT_FILTER，数字/大写保留，非法拒绝', () {
    String? codeOf(String frame) {
      try {
        SseAccumulator().feed(frame);
        return null;
      } on AgentApiException catch (e) {
        return e.errorCode;
      }
    }

    expect(codeOf('{"error":{"code":1301,"message":"x"}}'), 'CONTENT_FILTER');
    expect(codeOf('{"error":{"code":"4291","message":"x"}}'), '4291');
    expect(codeOf('{"error":{"code":"QUOTA_EXCEEDED","message":"x"}}'),
        'QUOTA_EXCEEDED');
    final bad = codeOf(
        '{"error":{"code":"http://$_sentinel/path","message":"$_sentinel"}}');
    expect(bad, isNull);
    try {
      SseAccumulator().feed(
          '{"error":{"code":"http://$_sentinel/path","message":"$_sentinel"}}');
      fail('expected');
    } on AgentApiException catch (e) {
      expect(e.message, ' 服务返回错误');
      expect('${e.message}${e.errorCode}${e.toString()}',
          isNot(contains(_sentinel)));
    }
    expect(logs.join(), contains('SSE error frame'));
    expect(logs.join(), contains(_sentinel)); // 仅调试日志允许原帧
  });

  test('5b. SSE 错误帧日志只记 code，message 原文零泄漏', () {
    try {
      SseAccumulator().feed(_filterBody);
      fail('expected');
    } on AgentApiException catch (_) {}
    final joined = logs.join();
    expect(joined, contains('SSE error frame'));
    expect(joined, contains('1301')); // 只记原始码，不记映射名与原文
    expect(joined, isNot(contains(_sentinel)));
    expect(joined, isNot(contains('不安全')));
  });

  test('6. toString 字节兼容 + SSE 错误帧不写入 message 原文', () {
    final e = AgentApiException('旧文本', statusCode: 429, errorCode: 'X');
    expect(e.toString(), 'AgentApiException: 旧文本');
    try {
      SseAccumulator().feed('{"error":{"code":"E","message":"原始错误"}}');
      fail('expected');
    } on AgentApiException catch (err) {
      expect(err.message, ' 服务返回错误');
      expect(err.message, isNot(contains('原始错误')));
    }
  });

  test('7. 不能直接 toString() 判签名（真形态字节无签名才不算过滤）', () async {
    // 注解伪装成含签名的字符串，但 ResponseBody.toString() 恒为
    // "Instance of ResponseBody"；此负例锁死不能拿 toString() 当 body。
    final e = await err(400, '{}');
    expect(e.errorCode, 'BAD_RESPONSE');
    expect(ResponseBody.fromString(_sentinel, 400).toString(),
        isNot(contains('1301')));
  });

  test('9. 取消在飞请求 → CANCELLED，且不进入重试环', () async {
    final adapter = _HangingAdapter();
    final client = AgentClient(
      baseUrl: 'http://127.0.0.1:1/v4/chat/completions',
      apiKey: 'synthetic-key',
      dio: Dio(),
    )..debugHttpClientAdapter = adapter;
    final draining = client
        .streamChat(messages: const [
      {'role': 'user', 'content': 'synthetic-task'}
    ], tools: const [])
        .drain<void>();
    await adapter.started.future;
    client.cancelCurrentRequest();
    await expectLater(
      draining,
      throwsA(isA<AgentApiException>()
          .having((e) => e.errorCode, 'errorCode', 'CANCELLED')),
    );
    expect(adapter.requests, hasLength(1), reason: '取消不得触发第二次 POST');
    expect(adapter.requests.single.cancelToken, isNotNull,
        reason: '真实 Options 必须携带 CancelToken');
  });

  test('10. Q1(a) 429+错误码1113：零重试，code=1113', () async {
    final adapter = _StatusAdapter(429, _quotaBody);
    final e = await _drive(adapter);
    expect(adapter.requests, hasLength(1), reason: '余额耗尽不该重试');
    expect(e.statusCode, 429);
    expect(e.errorCode, '1113');
  });

  test('11. Q1(b) 429+错误码1302：重试次数与现状一致，code=1302', () async {
    final adapter = _StatusAdapter(429, '{"error":{"code":"1302"}}');
    final e = await _drive(adapter);
    expect(adapter.requests, hasLength(3), reason: '限流仍重试至上限');
    expect(e.statusCode, 429);
    expect(e.errorCode, '1302');
  });

  test('12. Q1(c) 429+响应体不可解析：BAD_RESPONSE，重试次数不变', () async {
    final adapter = _StatusAdapter(429, 'not-a-json-envelope');
    final e = await _drive(adapter);
    expect(adapter.requests, hasLength(3));
    expect(e.statusCode, 429);
    expect(e.errorCode, 'BAD_RESPONSE');
  });

  test('13. Q1(c2) 429+顶层 code 作为退路仍取到业务码', () async {
    final adapter = _StatusAdapter(429, '{"code":1113}');
    final e = await _drive(adapter);
    expect(adapter.requests, hasLength(1));
    expect(e.errorCode, '1113');
  });

  test('14. Q1(e) 429 错误码只进日志码值，响应体样文零泄漏', () async {
    final adapter = _StatusAdapter(429, _quotaBody);
    await _drive(adapter);
    final joined = logs.join();
    expect(joined, isNot(contains(_quotaSentinel)));
    expect(joined, contains('code=1113'));
    expect(joined, contains('body=truncated,not-read'));
  });

  test('8. seam 保持真实请求形态：base URL/headers/responseType 未被替换', () async {
    final adapter = _StatusAdapter(401, '{}');
    await _drive(adapter);
    final o = adapter.requests.single;
    expect(o.responseType, ResponseType.stream);
    expect(o.method, 'POST');
    expect(o.headers['Content-Type'], 'application/json');
    expect(o.uri.host, '127.0.0.1');
    expect(o.data, isA<Map<String, Object?>>());
  });
}
