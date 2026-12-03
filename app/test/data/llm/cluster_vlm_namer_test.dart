/// 簇域 VLM 命名真协议测试（假 Dio）：请求体含图片+prompt、
/// 响应 JSON 容错解析（含嵌套/杂文）。
/// 2026-11-08 经折叠新入口 EventVlmNamer(kind: VlmNamerKind.cluster)
/// （原 ClusterVlmNamer 类删，用例保留原样）。
library;

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/event_vlm_namer.dart';

class _OkAdapter implements HttpClientAdapter {
  final List<Object?> bodies = [];
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? s, _) async {
    bodies.add(o.data);
    return ResponseBody.fromString(
        '{"choices":[{"message":{"content":"{\\"name\\": \\"布偶猫特写\\"}"}}]}',
        200, headers: {'content-type': ['application/json']});
  }
}

class _RawAdapter extends _OkAdapter {
  final String raw;
  _RawAdapter(this.raw);
  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? s, _) async {
    final escaped = raw.replaceAll('"', '\\"');
    return ResponseBody.fromString(
        '{"choices":[{"message":{"content":"$escaped"}}]}',
        200, headers: {'content-type': ['application/json']});
  }
}

void main() {
  test('组 prompt 调 MAAS：图片 base64 + 单一主体条款，解析 JSON 名', () async {
    final ad = _OkAdapter();
    final namer = EventVlmNamer(kind: VlmNamerKind.cluster, dio: Dio()..httpClientAdapter = ad);
    final name = await namer.nameEvent(
      repImages: [List.filled(64, 0xff)],
      n: 12,
      tagsLabel: 'cat x8 ragdoll x5',
      ocrLabel: '',
    );
    expect(name, '布偶猫特写');
    // 请求体校验：多模态 content 数组（image_url + text）
    final body = ad.bodies.single as Map<String, dynamic>;
    final content = ((body['messages'] as List).first
        as Map<String, dynamic>)['content'] as List;
    expect(content.first['type'], 'image_url');
    expect((content.last['text'] as String), contains('单一主体'));
    expect((content.last['text'] as String), contains('12张'));
  });

  test('容错解析：杂文包裹 JSON 仍取出 name', () async {
    final dio = Dio()
      ..httpClientAdapter = _RawAdapter('好的，结果是 {"name":"夜市小吃"} 请查收');
    final namer = EventVlmNamer(kind: VlmNamerKind.cluster, dio: dio);
    final name = await namer.nameEvent(
        repImages: [List.filled(8, 1)], n: 3, tagsLabel: '', ocrLabel: '');
    expect(name, '夜市小吃');
  });
}
