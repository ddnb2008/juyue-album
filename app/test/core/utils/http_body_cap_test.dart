/// 有界读 HTTP 响应体回归（安全批次 1 m5，2026-12-01）。
///
/// 覆盖共享 [readBodyCapped] 的正常/超限两路，以及 enrich HttpClient 两处
/// 消费点（成功体超限抛 StateError、错误体 100KiB 有界截断）的接线。
/// 本地 HttpServer 回环（127.0.0.1:0），零外部依赖、零真实凭证。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/utils/http_body_cap.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';

void main() {
  test('m5 readBodyCapped：未超限返回全文（含多字节 UTF-8 分块）', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      // 分两块写，第二块含多字节 UTF-8 字符（跨块边界不得丢字节）。
      req.response.add(utf8.encode('你好，'));
      req.response.write('world 测试');
      await req.response.close();
    });
    final client = HttpClient();
    addTearDown(client.close);
    final resp = await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/'))
        .then((r) => r.close());
    final text = await readBodyCapped(resp, maxBytes: 1024);
    expect(text, '你好，world 测试');
  });

  test('m5 readBodyCapped：超限抛 StateError（消息含上限）且连接被排空', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final sent = Completer<void>();
    server.listen((req) async {
      await req.drain<void>();
      req.response.contentLength = 129;
      req.response.add(Uint8List(129)); // 上限 128 + 1 字节
      await req.response.close();
      sent.complete();
    });
    final client = HttpClient();
    addTearDown(client.close);
    final resp = await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/'))
        .then((r) => r.close());
    await expectLater(
      readBodyCapped(resp, maxBytes: 128),
      throwsA(isA<StateError>()
          .having((e) => e.toString(), 'message', contains('响应体超限'))
          .having((e) => e.toString(), 'cap', contains('128'))),
    );
    // 服务端把全部 129 字节写完并正常 close（读端排空使连接走到末尾，
    // 而不是在超限处直接掐断导致写端异常）。
    await sent.future.timeout(const Duration(seconds: 3));
  });

  test('m5 enrichOne：成功响应超过 4 MiB 上限按 StateError 失败，不进 jsonDecode',
      () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
      req.response.statusCode = 200;
      req.response.contentLength = 5 << 20;
      req.response.write('x' * (5 << 20));
      await req.response.close();
    });
    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    await expectLater(
      client.enrichOne(
        photoId: 'p_cap',
        uploadBytes: Uint8List.fromList(List.filled(64, 0x61)),
        width: 10,
        height: 10,
      ),
      throwsA(isA<StateError>()), // 旧代码无 cap：5MiB 喂进 jsonDecode 抛 FormatException
    );
  });

  test('m5 enrich 错误体有界：100 KiB 错误体仍抛 EnrichHttpException，body 截到 200 字符',
      () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
      req.response.statusCode = 429;
      req.response.write('e' * 102400);
      await req.response.close();
    });
    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    try {
      await client.enrichOne(
        photoId: 'p_err',
        uploadBytes: Uint8List.fromList(List.filled(64, 0x61)),
        width: 10,
        height: 10,
      );
      fail('expected EnrichHttpException');
    } on EnrichHttpException catch (e) {
      expect(e.statusCode, 429);
      expect(e.body.length, 200);
    }
  });
}
