/// SO 客户端测试（plan 2026-09-26 Task 2；2026-09-27 终验收轮按真机
/// 实测格式重写）：手写 mock Dio adapter（pubspec 无 http_mock_adapter，
/// 沿 tongyi/doubao 测试模式），零真网络——真实 answers 分题嵌套解析/
/// 请求体契约（questions 复数 + choice criteria=Map）/缺省字段/分题
/// 缺失 fail-open/3 次重试/空输入短路/旧扁平形态 null（fail-open 回归锁）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/llm/so_client.dart';

/// handler 返回 String=200 响答体；返回 null=模拟网络异常。
class _MockAdapter implements HttpClientAdapter {
  final Object? Function() handler;
  var calls = 0;
  final bodies = <Map<String, Object?>>[];

  _MockAdapter(this.handler);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    bodies.add((options.data as Map).cast<String, Object?>());
    final out = handler();
    if (out is String) {
      return ResponseBody.fromString(out, 200,
          headers: {'content-type': ['application/json']});
    }
    throw DioException.connectionError(
        requestOptions: options, reason: 'simulated', error: StateError('boom'));
  }
}

_Script _script(Object? Function() h) {
  final a = _MockAdapter(h);
  return (SoClient(dio: Dio()..httpClientAdapter = a), a);
}

typedef _Script = (SoClient, _MockAdapter);

/// 真机实测应答形态（2026-09-27 终验收证据）。
String _realBody() => jsonEncode({
      'answers': {
        'carrier': {
          'type': 'choice',
          'choice': 'paper',
          'confidence': 0.68,
          'probabilities': {'paper': 0.68, 'object': 0.1, 'screen': 0.2, 'signage': 0.02},
        },
        'is_doc': {'type': 'noul', 'noul': 0.12},
      },
      'usage': {'total_tokens': 150},
      'latency_ms': 187,
    });

void main() {
  test('真实形态解析：answers.{qid} 分题嵌套（choice+confidence / noul）', () async {
    final (c, _) = _script(_realBody);
    final ans = await c.askQuestions(
      state: {'ocr_text': 'hello'},
      questions: {
        'carrier': {'type': 'choice'},
        'is_doc': {'type': 'noul'},
      },
    );
    expect(ans, isNotNull);
    expect(ans!['carrier']!.choice, 'paper');
    expect(ans['carrier']!.confidence, 0.68);
    expect(ans['is_doc']!.noul, 0.12);
  });

  test('请求体契约：questions 复数键 + criteria Map + state/model 透传', () async {
    final (c, a) = _script(_realBody);
    await c.askQuestions(state: {'x': 1}, questions: {
      'carrier': {
        'type': 'choice',
        'criteria': {'paper': '纸质', 'object': '物件'},
      },
    });
    final body = a.bodies.single;
    expect(body['model'], AppConfig.soModel);
    expect(body['state'], {'x': 1});
    final qs = body['questions'] as Map<String, Object?>;
    final carrier = qs['carrier'] as Map<String, Object?>;
    expect(carrier['criteria'], isA<Map>());
    expect((carrier['criteria'] as Map).keys, ['paper', 'object']);
  });

  test('choice 缺 confidence 默认 0；noul 数值可解析', () async {
    final (c, _) = _script(() => jsonEncode({
          'answers': {
            'dir': {'type': 'choice', 'choice': 'object'},
            'p': {'type': 'noul', 'noul': 0.66},
          },
        }));
    final ans = await c.askQuestions(
        state: {}, questions: {'dir': {'type': 'choice'}, 'p': {'type': 'noul'}});
    expect(ans!['dir']!.confidence, 0);
    expect(ans['p']!.noul, 0.66);
  });

  test('分题缺失：answers 有结构但缺 qid → 该 qid 缺席（消费方 fail-open）', () async {
    final (c, _) = _script(() => jsonEncode({
          'answers': {
            'carrier': {'type': 'choice', 'choice': 'paper', 'confidence': 0.9},
          }, // is_doc 缺席
        }));
    final ans = await c.askQuestions(
        state: {}, questions: {'carrier': {'type': 'choice'}, 'is_doc': {'type': 'noul'}});
    expect(ans!.containsKey('is_doc'), isFalse);
    expect(ans['carrier']!.choice, 'paper');
  });

  test('旧扁平形态：契约收窄后解析 null（fail-open 回归锁）', () async {
    final (c, a) = _script(
        () => '{"answer":{"choice":"paper","confidence":0.81,"noul":0.3}}');
    final ans = await c.askQuestions(
        state: {}, questions: {'dir': {'type': 'choice'}});
    expect(ans, isNull);
    expect(a.calls, 3);
  });

  test('网络异常：3 次退避重试后 null（fail-open）', () async {
    final (c, a) = _script(() => null);
    final ans = await c.askQuestions(
        state: {}, questions: {'dir': {'type': 'choice'}});
    expect(ans, isNull);
    expect(a.calls, 3);
  });

  test('200 无 answers 无兜底键：重试耗尽后 null', () async {
    final (c, a) = _script(() => '{"foo": 1}');
    final ans = await c.askQuestions(
        state: {}, questions: {'dir': {'type': 'choice'}});
    expect(ans, isNull);
    expect(a.calls, 3);
  });

  test('classifyCarrier：空文本短路不发请求', () async {
    final (c, a) = _script(_realBody);
    expect(await c.classifyCarrier('   '), isNull);
    expect(a.calls, 0);
  });

  test('classifyCarrier：state 截 200 字 + 双题（criteria Map 四选项）+ 组装', () async {
    final (c, a) = _script(_realBody);
    final r = await c.classifyCarrier('试' * 300);
    expect(r, (carrier: 'paper', conf: 0.68, isDoc: 0.12));
    final state = a.bodies.single['state'] as Map<String, Object?>;
    expect((state['ocr_text'] as String).length, 200);
    final qs = a.bodies.single['questions'] as Map<String, Object?>;
    final carrier = qs['carrier'] as Map<String, Object?>;
    expect((carrier['criteria'] as Map).keys,
        ['paper', 'object', 'screen', 'signage']);
    expect(qs['is_doc'], isNotNull); // noul 双题合并一次请求
  });

  test('classifyCarrier：is_doc 题缺失 → null（fail-open）', () async {
    final (c, _) = _script(() => jsonEncode({
          'answers': {
            'carrier': {'type': 'choice', 'choice': 'paper', 'confidence': 0.9},
          },
        }));
    expect(await c.classifyCarrier('试卷全文'), isNull);
  });

  test('classifyDir：五选项 criteria Map + 结果透传', () async {
    final (c, a) = _script(() => jsonEncode({
          'answers': {
            'dir': {'type': 'choice', 'choice': 'scan', 'confidence': 0.93},
          },
        }));
    final r = await c.classifyDir('证件扫描');
    expect(r, (route: 'scan', conf: 0.93));
    final qs = a.bodies.single['questions'] as Map<String, Object?>;
    final dir = qs['dir'] as Map<String, Object?>;
    expect((dir['criteria'] as Map).keys,
        ['camera', 'scan', 'screenshot', 'saved', 'other']);
  });

  test('so_client 5xx 重试 2 次后 null（P1-8）', () async {
    final (c, a) = _script(() {
      throw DioException(
        requestOptions: RequestOptions(path: AppConfig.soUrl),
        response: Response(
          requestOptions: RequestOptions(path: AppConfig.soUrl),
          statusCode: 500,
        ),
        type: DioExceptionType.badResponse,
      );
    });
    final ans = await c.askQuestions(
        state: {}, questions: {'test': {'type': 'choice'}});
    expect(ans, isNull);
    // 期望：初次失败后，退避重试 2 次（共 3 次请求）
    expect(a.calls, 3, reason: '5xx 应重试 2 次（共 3 次请求）');
  });

  test('so_client 4xx 非 429 不重试立即返回 null（P1-8）', () async {
    final (c, a) = _script(() {
      throw DioException(
        requestOptions: RequestOptions(path: AppConfig.soUrl),
        response: Response(
          requestOptions: RequestOptions(path: AppConfig.soUrl),
          statusCode: 400,
        ),
        type: DioExceptionType.badResponse,
      );
    });
    final ans = await c.askQuestions(
        state: {}, questions: {'test': {'type': 'choice'}});
    expect(ans, isNull);
    expect(a.calls, 1, reason: '4xx 非 429 应立即返回，不重试');
  });
}
