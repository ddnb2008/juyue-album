/// tongyi-embedding-vision-plus 客户端测试（2026-09-19 换模）：
/// 批拆分/并发、done 跳过、5xx 重试、文本批、解析与维度校验。
library;

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/embedding/tongyi_embedding.dart';

String _resp(int n) {
  final emb = List.generate(AppConfig.embeddingDim, (i) => (i % 7) * 0.1);
  final nums = emb.map((x) => x.toStringAsFixed(2)).join(',');
  final items =
      List.generate(n, (i) => '{"index":$i,"embedding":[$nums]}').join(',');
  return '{"output":{"embeddings":[$items]}}';
}

/// 脚本化适配器（镜像 wemm_embedding_test 模式）：
/// failFirst>0 时前 N 次请求回 500；其余按请求 contents 条数回 N 向量。
class _ScriptAdapter implements HttpClientAdapter {
  _ScriptAdapter({this.failFirst = 0, this.failFirst400 = 0, this.fail400Body = ''});

  int failFirst;
  int failFirst400;      // 前 N 次回 400（优先于 failFirst）
  String fail400Body;    // 400 响应体
  var calls = 0;
  final bodies = <Object?>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    bodies.add(options.data);
    if (failFirst400 > 0) {
      failFirst400--;
      return ResponseBody.fromString(fail400Body, 400,
          headers: {'content-type': ['application/json']});
    }
    if (failFirst > 0) {
      failFirst--;
      return ResponseBody.fromString('{"error":"boom"}', 500,
          headers: {'content-type': ['application/json']});
    }
    final data = options.data as Map<String, Object?>;
    final contents = (data['input'] as Map<String, Object?>)['contents'] as List;
    return ResponseBody.fromString(_resp(contents.length), 200,
        headers: {'content-type': ['application/json']});
  }
}

TongyiEmbeddingClient _client(_ScriptAdapter a) {
  final dio = Dio(BaseOptions(baseUrl: AppConfig.tongyiUrl));
  dio.httpClientAdapter = a;
  return TongyiEmbeddingClient(apiKey: 'k', dio: dio, batchConcurrency: 1);
}

List<({String photoId, File thumb})> _files(int n) {
  final dir = Directory.systemTemp.createTempSync('tongyi');
  addTearDown(() => dir.deleteSync(recursive: true));
  return [
    for (var i = 0; i < n; i++)
      (
        photoId: 'p$i',
        thumb: File('${dir.path}/t$i.jpg')..writeAsBytesSync(List.filled(16, 1)),
      ),
  ];
}

void main() {
  test('批量图片：单调用 N 图、回调 N 个 1152 维向量、模型名与 data URI 正确', () async {
    final a = _ScriptAdapter();
    final c = _client(a);
    final out = <EmbeddingResult>[];
    final failed = await c.embedAll(
        items: _files(3), doneIds: const {}, onResult: out.add);
    expect(failed, isEmpty);
    expect(out.length, 3);
    expect(out.first.vector.length, 1152);
    final body = a.bodies.single as Map<String, Object?>;
    expect(body['model'], 'tongyi-embedding-vision-plus');
    final contents = (body['input'] as Map<String, Object?>)['contents'] as List;
    expect(contents.length, 3);
    expect(((contents.first as Map)['image'] as String)
        .startsWith('data:image/jpeg;base64,'), isTrue);
    expect(a.calls, 1);
  });

  test('超过 embedBatchN 自动拆批：16+3 → 2 次调用，进度回调完整', () async {
    final a = _ScriptAdapter();
    final c = _client(a);
    final files = _files(AppConfig.embedBatchN + 3);
    var progress = 0;
    await c.embedAll(
        items: files,
        doneIds: const {},
        onResult: (_) {},
        onProgress: (d, t) => progress = d);
    expect(a.calls, 2);
    expect(progress, files.length);
  });

  test('doneIds 跳过已向量化', () async {
    final a = _ScriptAdapter();
    final out = <EmbeddingResult>[];
    await _client(a).embedAll(
        items: _files(3), doneIds: {'p1'}, onResult: out.add);
    expect(out.length, 2);
    expect(out.map((r) => r.photoId), ['p0', 'p2']);
    expect(a.calls, 1);
  });

  test('5xx 退避重试后成功（两次调用）', () async {
    final a = _ScriptAdapter(failFirst: 1);
    final v = await _client(a).embedOne(_files(1).single.thumb);
    expect(v.length, 1152);
    expect(a.calls, 2);
  });

  test('文本单条与批量：走同端点、contents 为 text 条目、批自动分块', () async {
    final a = _ScriptAdapter();
    final c = _client(a);
    final vs = await c.embedTextBatch(['甲', '乙']);
    expect(vs.length, 2);
    final contents =
        ((a.bodies.single as Map)['input'] as Map)['contents'] as List;
    expect(contents, [
      {'text': '甲'},
      {'text': '乙'},
    ]);
    final v1 = await c.embedText('青岛之旅');
    expect(v1.length, AppConfig.embeddingDim);
  });

  test('缩略图大小检查：>1MB 跳过并打印警告', () async {
    // 创建临时目录与文件
    final dir = Directory.systemTemp.createTempSync('tongyi_size');
    final largeFile = File('${dir.path}/large.jpg')
      ..writeAsBytesSync(List.filled(1024 * 1024 + 1, 0xFF)); // >1MB
    final smallFile = File('${dir.path}/small.jpg')
      ..writeAsBytesSync(List.filled(100, 0xFF)); // <1MB

    // 捕获 debugPrint 输出
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };

    try {
      final a = _ScriptAdapter();
      final c = _client(a);
      final out = <EmbeddingResult>[];
      final failed = await c.embedAll(
          items: [
            (photoId: 'large', thumb: largeFile),
            (photoId: 'small', thumb: smallFile),
          ],
          doneIds: const {},
          onResult: out.add);

      // 批次中 large 被跳过 → 向量数不匹配 → 逐张重试
      // 重试时 large 单独调用（内容为空→返回空→.single 抛异常→失败）
      // small 单独调用成功
      expect(out.length, 1);
      expect(out.first.photoId, 'small');
      expect(failed.contains('large'), isTrue);
      // 警告日志被打印（批次阶段和重试阶段各一次）
      expect(logs.any((l) => l.contains('WARN') && l.contains('> 1MB')), isTrue);
    } finally {
      debugPrint = originalDebugPrint;
      await dir.delete(recursive: true);
    }
  });

  test('400 transient server-bug signature is retried, not fatal', () async {
    final a = _ScriptAdapter(
        failFirst400: 1,
        fail400Body:
            '{"code":"BadRequest","message":"get feature error: \'DynamicCache\' object has no attribute \'get_usable_length\'"}');
    final c = _client(a);
    final v = await c.embedText('水果蔬菜特写 主题的照片合集');
    expect(v.length, AppConfig.embeddingDim);
    expect(a.calls, 2); // 1 次 400 + 1 次成功
  });

  test('400 with non-transient body still throws immediately', () async {
    final a = _ScriptAdapter(
        failFirst400: 5, fail400Body: '{"code":"InvalidParameter"}');
    final c = _client(a);
    await expectLater(c.embedText('x'), throwsA(isA<DioException>()));
    expect(a.calls, 1); // 未重试
  });
}
