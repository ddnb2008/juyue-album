/// enrich 非 200 状态分类回归（2026-11-10 T15/E15）：此前所有非 200 都抛
/// 同一个 HttpException，429（限流）与 400（参数错）无法区分，补扫轮把
/// 同批失败立刻重打进限流窗口。本文件用真实本地 HttpServer（127.0.0.1:0，
/// 零依赖）验证 EnrichHttpException 的分类语义与 Retry-After 双形态解析。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/data/enrich/enrich_client.dart';

void main() {
  late HttpServer server;
  late StreamSubscription<HttpRequest> serve;
  late EnrichClient client;

  // 每用例改写，handler 在请求到达时读取当前值（每用例前置重置防泄漏）。
  var status = 200;
  String? retryAfter;

  setUp(() async {
    status = 200;
    retryAfter = null;
    server = await HttpServer.bind('127.0.0.1', 0);
    serve = server.listen((req) async {
      await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
      req.response.statusCode = status;
      if (retryAfter != null) {
        req.response.headers.set('Retry-After', retryAfter!);
      }
      req.response.write('err-body');
      await req.response.close();
    });
    client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
  });

  tearDown(() async {
    await serve.cancel();
    await server.close(force: true);
  });

  Future<EnrichHttpException> enrichExpectFail() async {
    try {
      await client.enrichOne(
        photoId: 'p_status',
        uploadBytes: Uint8List.fromList(List.filled(64, 0x61)),
        width: 10,
        height: 10,
      );
    } on EnrichHttpException catch (e) {
      return e;
    }
    fail('expected EnrichHttpException');
  }

  test('429 → isRateLimited/isTransient true，Retry-After delta-seconds 解析', () async {
    status = 429;
    retryAfter = '42';
    final e = await enrichExpectFail();
    expect(e.isRateLimited, isTrue);
    expect(e.isTransient, isTrue);
    expect(e.retryAfter, const Duration(seconds: 42));
    expect(e.toString(), contains('enrich HTTP 429')); // 旧日志 grep 兼容
  });

  test('503 → isTransient true，isRateLimited false', () async {
    status = 503;
    final e = await enrichExpectFail();
    expect(e.isTransient, isTrue);
    expect(e.isRateLimited, isFalse);
  });

  test('400 → 参数错，两标志皆 false（不得当瞬态重试）', () async {
    status = 400;
    final e = await enrichExpectFail();
    expect(e.isTransient, isFalse);
    expect(e.isRateLimited, isFalse);
    expect(e.retryAfter, isNull);
  });

  test('Retry-After HTTP-date 形态可解析（过期钳 0，非 null）', () async {
    status = 429;
    retryAfter = 'Wed, 21 Oct 2015 07:28:00 GMT';
    final e = await enrichExpectFail();
    expect(e.retryAfter, isNotNull);
    expect(e.retryAfter, greaterThanOrEqualTo(Duration.zero));
  });

  test('Retry-After 垃圾值 → null（不抛）', () async {
    status = 500;
    retryAfter = 'not-a-date';
    final e = await enrichExpectFail();
    expect(e.retryAfter, isNull);
    expect(e.isTransient, isTrue);
  });

  test('F3：错误体挂死时按 _timeout 有界返回，不永久悬挂', () async {
    // 服务器把头发出来、body 永不结束（真实网关在过载时的形态）。
    // 修前该 join 无 timeout：worker 永久卡住，48 个全卡则 enrich 无限挂起。
    await serve.cancel();
    final hang = await HttpServer.bind('127.0.0.1', 0);
    final sub = hang.listen((req) async {
      await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
      req.response.statusCode = 429;
      req.response.headers.set('Retry-After', '1');
      req.response.write('partial-body'); // 不 close → body 流不结束
    });
    final quick = EnrichClient(
      url: 'http://127.0.0.1:${hang.port}/api/v1/enrich',
      token: 't',
      timeout: const Duration(milliseconds: 300),
    );
    final sw = Stopwatch()..start();
    await expectLater(
      quick.enrichOne(
        photoId: 'p_hang',
        uploadBytes: Uint8List.fromList(List.filled(64, 0x61)),
        width: 10,
        height: 10,
      ),
      throwsA(isA<EnrichHttpException>().having(
          (e) => e.statusCode, 'statusCode', 429)),
    );
    sw.stop();
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
        reason: '错误体读取必须有界；无界 = enrich 阶段永久挂起');
    await sub.cancel();
    await hang.close(force: true);
  });
}
