import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('agent_err_map_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/tmp/p1.jpg',
        sha256: 's1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16)));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  /// 真实 AgentClient.streamChat（include Dio 适配层、重试门、SSE 帧
  /// 解析）→ 真实 AgentLoop → 真实 AssistantController 文案开关。
  /// 适配器只替换 HTTP 字节源，不动请求参数、错误包装或 UI 路径。
  Future<String> runCase({required int statusCode, required String body}) async {
    final client = AgentClient(
        baseUrl: 'http://127.0.0.1:1/chat/completions',
        apiKey: 'test-key');
    client.debugHttpClientAdapter =
        _FixedBodyAdapter(statusCode: statusCode, body: body);
    final c = AssistantController.forTest(
      db,
      client,
      depsFactory: () => ToolDeps(db: db, search: h.noSearch()),
    );
    await c.send('你好');
    final bubble = c.state.entries.whereType<AssistantBubble>().last;
    c.dispose();
    return bubble.text;
  }

  test('真实 streamChat：400 内容过滤签名 → 内容过滤人话，正文不泄漏',
      () async {
    final text = await runCase(
      statusCode: 400,
      body: '{"error":{"message":"不安全或敏感内容","code":"1301"}}',
    );
    expect(text, '内容未通过安全校验，请换更中性的描述或缩小问题范围');
    expect(text, isNot(contains('1301')));
  });

  test('真实 streamChat：400 非风控签名 → 照实提示人话', () async {
    final text = await runCase(
      statusCode: 400,
      body: '{"error":{"message":"bad request","code":"1300"}}',
    );
    expect(text, '模型没有接受这次请求，换个说法再试一次');
    expect(text, isNot(contains('bad request')));
  });

  test('真实 streamChat：429 → 额度人话', () async {
    final text = await runCase(
      statusCode: 429,
      body: '{"error":{"message":"rate limit","code":"1302"}}',
    );
    expect(text, '当前用量已达上限，请稍后再试');
  });

  test('Q1(d) 真实 streamChat：429+1113 → 充值人话', () async {
    final text = await runCase(
      statusCode: 429,
      body: '{"error":{"code":"1113","message":"余额不足或无可用资源包，请充值。"}}',
    );
    expect(text, '余额不足或资源包已用完，请充值后再试');
    expect(text, isNot(contains('1113')));
  });

  test('Q1(d2) 真实 streamChat：429+1302 仍为额度人话', () async {
    final text = await runCase(
      statusCode: 429,
      body: '{"error":{"message":"rate limit","code":"1302"}}',
    );
    expect(text, '当前用量已达上限，请稍后再试');
  });

  for (final status in [401, 403]) {
    test('真实 streamChat：$status → 鉴权人话且不宣称具体原因', () async {
      final text = await runCase(
        statusCode: status,
        body: '{"error":{"message":"invalid bearer token","code":"1303"}}',
      );
      expect(text, '服务暂时不可用，请稍后再试（不是你的设置问题）');
      expect(text, isNot(contains('$status')));
    });
  }

  test('真实 streamChat：SSE error 帧 1301 → 内容过滤人话', () async {
    final text = await runCase(
      statusCode: 200,
      body: 'data: {"error":{"message":"不安全或敏感内容","code":"1301"}}\n\n'
          'data: [DONE]\n\n',
    );
    expect(text, '内容未通过安全校验，请换更中性的描述或缩小问题范围');
    expect(text, isNot(contains('1301')));
  });
}

/// 只替换 HTTP 字节源：按给定状态码返回固定 ResponseBody（Dio 仍按
/// ResponseType.stream 走完真实 streamChat 链路）。
class _FixedBodyAdapter implements HttpClientAdapter {
  _FixedBodyAdapter({required this.statusCode, required this.body});
  final int statusCode;
  final String body;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(body, statusCode,
        headers: {'content-type': ['text/event-stream']});
  }
}
