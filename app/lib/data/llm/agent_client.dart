/// 智谱 GLM agent 通道（M6 spec §3.1/§3.2，2026-10-03 流式拍板）。
///
/// - WireMessage = 请求侧消息的原始 JSON 形态（历史即线格式，避免
///   平行类型系统）；工厂函数给出全部合法形态。
/// - SSE：`data: {...}` 增量帧 + `data: [DONE]` 结束帧；tool_calls 的
///   arguments 跨增量碎片到达，SseAccumulator 按 index 累积拼装。
/// - 重试：so_client 同款语义（3 次退避 400<<attempt ms；4xx 非 429
///   不重试）；已吐出首事件后不再重试（半途流无法安全重放）。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';

typedef WireMessage = Map<String, Object?>;

const String kSseDone = '[DONE]';

/// A15/T14：SSE 行缓冲上限——服务端发无换行病态流时 buf 无界增长；
/// 正常增量帧 <4KB，4MB 足够宽容，超限中止（AgentApiException 走
/// 既有错误路径，气泡仍是人话文案）。
const int kSseBufCap = 4 * 1024 * 1024;

/// 400 错误体只为此签名做窄读，超过即停止（不解析、不落字段/日志）。
const int kErrorBodyCap = 8 * 1024;
/// 429 只读错误码，4 KiB 上限足够错误信封（正文绝不落字段/日志）。
const int kHttpErrorCodeBodyCap = 4 * 1024;
const String kContentFilterCode = 'CONTENT_FILTER';
final RegExp _kErrorCodePattern = RegExp(r'^[0-9]{3,6}$|^[A-Z_]{3,32}$');
const List<String> _kContentFilterSignatures = ['1301', '不安全', '敏感内容'];

/// SSE 帧 code 只允许数字业务码或大写枚举名；其它一律丢弃。
String? _whitelistedErrorCode(Object? code) {
  // JSON 数字码（如 1301）与字符串码同待；非字符串/越界一律丢弃。
  final v = code is String ? code.trim() : code?.toString() ?? '';
  if (v.isEmpty || v.length > 32) return null;
  return _kErrorCodePattern.hasMatch(v) ? v : null;
}

/// 读 Dio 流式错误体文本（超限放弃）；文本只活在调用栈内，不进字段/日志。
Future<String?> _readErrorBodyText(dynamic data,
    {int cap = kErrorBodyCap}) async {
  if (data is! ResponseBody) return null;
  final bytes = <int>[];
  await for (final chunk in data.stream) {
    bytes.addAll(chunk);
    if (bytes.length > cap) return null;
  }
  return utf8.decode(bytes, allowMalformed: true);
}

/// 仅在 400 时读 Dio 原始 ResponseBody 的字节找固定风控签名；
/// 解码文本只活在本函数内，绝不进入异常字段/日志/消息。
bool _textHasContentFilterSignature(String text) {
  for (final sig in _kContentFilterSignatures) {
    if (text.contains(sig)) return true;
  }
  return false;
}

/// 429 错误信封只读业务码：先 error.code，退而顶层 code；只收白名单，
/// message 等正文一律丢弃。读出的码挂在 DioException.extra 上供外层包装用，
/// 避免同一 ResponseBody 流被消费两次。
String? _codeFromErrorText(String text) {
  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final error = decoded['error'];
  for (final candidate in <Object?>[
    if (error is Map) error['code'],
    decoded['code'],
  ]) {
    final code = _whitelistedErrorCode(candidate);
    if (code != null) return code;
  }
  return null;
}

WireMessage sysMsg(String s) => {'role': 'system', 'content': s};

WireMessage userText(String s) => {'role': 'user', 'content': s};

/// 带图用户消息（智谱多模态 content 数组；base64 data URI，本地图不上
/// 公网）。图片消息由 AgentLoop 注入并在轮末焚毁（spec §3.2）。
WireMessage userWithImages(String text, List<String> dataUris) => {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
        for (final u in dataUris)
          {'type': 'image_url', 'image_url': {'url': u}},
      ],
    };

/// assistant 回声消息：请求历史须原样带回 tool_calls（智谱/OpenAI 同款）。
WireMessage assistantMsg(
        String? content, List<Map<String, Object?>> toolCalls) =>
    {
      'role': 'assistant',
      'content': content ?? '',
      if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
    };

/// 工具结果回传（智谱 schema：content 恒纯文本 string，不能放图片块）。
WireMessage toolMsg(String toolCallId, String content) =>
    {'role': 'tool', 'tool_call_id': toolCallId, 'content': content};

class AgentToolCall {
  const AgentToolCall(this.id, this.name, this.arguments);
  final String id;
  final String name;
  final String arguments; // JSON 字符串，调用方 jsonDecode
}

class AgentCompletion {
  const AgentCompletion(this.content, this.toolCalls);
  final String? content;
  final List<AgentToolCall> toolCalls;
}

class AgentStreamEvent {
  const AgentStreamEvent({this.contentDelta, this.done});
  final String? contentDelta;
  final AgentCompletion? done; // 仅 finish 时非 null
}

/// 智谱业务错误帧（{"error":{...}}）。
/// toString() 文本兼容是契约，message 字段不保证稳定。
class AgentApiException implements Exception {
  AgentApiException(this.message, {this.statusCode, this.errorCode});
  final String message;
  final int? statusCode;
  final String? errorCode;
  @override
  String toString() => 'AgentApiException: $message';
}

/// 连接阶段守卫超时（真机 2026-10-05 实证：飞行模式下 Dio connectTimeout(15s)
/// 数分钟不触发，且 Dart Stream.timeout 对「async* 首 yield 前悬挂」有盲区）。
/// 非 DioException → 不进 streamChat 重试；非 TimeoutException → 不被
/// agent_loop 的 SSE 静默 catch 吞掉，直通 controller 专属文案。
class AgentNetworkTimeout implements Exception {
  const AgentNetworkTimeout();
  @override
  String toString() => '网络连接超时';
}

/// 字节流 → `data: ` 载荷行（处理跨 chunk 截断/CRLF/注释行）。
Stream<String> sseDataLines(Stream<List<int>> bytes) async* {
  final buf = <int>[];
  await for (final chunk in bytes) {
    buf.addAll(chunk);
    if (buf.length > kSseBufCap) {
      throw AgentApiException('SSE 帧超 $kSseBufCap 字节未换行（异常流，中止）');
    }
    var nl = buf.indexOf(10); // \n
    while (nl >= 0) {
      var lineEnd = nl;
      if (lineEnd > 0 && buf[lineEnd - 1] == 13) lineEnd--; // \r
      final line = utf8.decode(buf.sublist(0, lineEnd));
      buf.removeRange(0, nl + 1);
      if (line.startsWith('data: ')) yield line.substring(6);
      nl = buf.indexOf(10);
    }
  }
  if (buf.isNotEmpty) {
    final line = utf8.decode(buf);
    if (line.startsWith('data: ')) yield line.substring(6);
  }
}

/// SSE 增量累积器（纯逻辑，无 IO）。
class SseAccumulator {
  final _content = StringBuffer();
  final _builders = <int, _TcBuilder>{};

  /// 喂一帧 `data: ` 后的 JSON 串。返回需上抛的事件（content 增量），
  /// tool_calls 增量静默累积，error 帧抛 [AgentApiException]。
  AgentStreamEvent? feed(String dataJson) {
    final obj = jsonDecode(dataJson);
    if (obj is Map && obj['error'] is Map) {
      final e = obj['error'] as Map;
      // 开发者原帧仅走调试日志；异常字段只装白名单码，绝不装 message。
      if (kDebugMode) debugPrint('[agent-http] SSE error frame: ${e['code']}');
      final rawCode = _whitelistedErrorCode(e['code']);
      final code = rawCode == '1301' ? kContentFilterCode : rawCode;
      throw AgentApiException('${code ?? ''} 服务返回错误',
          errorCode: code);
    }
    if (obj is! Map) return null;
    final choices = obj['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final delta = (choices.first as Map)['delta'];
    if (delta is! Map) return null;
    // content 与 tool_calls 可能同帧到达（协议允许混合）；
    // content 处理后继续累积 tool_calls，不能 early return。
    String? contentDelta;
    final c = delta['content'];
    if (c is String && c.isNotEmpty) {
      _content.write(c);
      contentDelta = c;
    }
    final tcs = delta['tool_calls'];
    if (tcs is List) {
      for (final raw in tcs) {
        if (raw is! Map) continue;
        // 协议要求 index；缺失视为首个调用（降级）
        final idx = (raw['index'] as num?)?.toInt() ?? 0;
        final b = _builders.putIfAbsent(idx, _TcBuilder.new);
        final fn = raw['function'];
        if (raw['id'] is String && (raw['id'] as String).isNotEmpty) b.id = raw['id'] as String;
        if (fn is Map) {
          if (fn['name'] is String) b.name = fn['name'] as String;
          if (fn['arguments'] is String) b.args.write(fn['arguments']);
        }
      }
    }
    return contentDelta != null
        ? AgentStreamEvent(contentDelta: contentDelta)
        : null;
  }

  AgentCompletion finish() => AgentCompletion(
        _content.toString(),
        [
          for (final b in _builders.values)
            if (b.id != null && b.id!.isNotEmpty)
              AgentToolCall(b.id!, b.name ?? '', b.args.toString()),
        ],
      );
}

class _TcBuilder {
  String? id;
  String? name;
  final args = StringBuffer();
}

/// loop 依赖的通道接口（T7 AgentLoop / T8 controller 用 fake 实现）。
abstract interface class AgentChannel {
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  });
}

class AgentClient implements AgentChannel {
  AgentClient({String? baseUrl, String? apiKey, String? model, Dio? dio,
      this.retryDelays = const [
        Duration(milliseconds: 400),
        Duration(milliseconds: 800)
      ],
      this.sleep = Future.delayed,
      this.connectGuard = const Duration(seconds: 20),
      this.thinking = true})
      : _baseUrl = baseUrl ?? AppConfig.agentBaseUrl,
        _apiKey = apiKey ?? AppConfig.agentApiKey,
        _model = model ?? AppConfig.agentModel,
        _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 60),
            ));

  final String _baseUrl;
  final String _apiKey;
  final String _model;
  final Dio _dio;

  /// 退避表：长度 N = 最多 N+1 次请求；第 k 次重试前等 retryDelays[k-1]。
  final List<Duration> retryDelays;

  /// 等待接缝（F3 测试注入假等待，生产=真实 Future.delayed）。
  final Future<void> Function(Duration) sleep;

  final Duration connectGuard;

  /// 大脑请求恒开思考（智谱字段）；旁路请求关掉思考（百炼字段）。
  final bool thinking;

  /// 会话命名副请求工厂：走判官 MaaS 专属实例与 key，不思考。
  /// 当前唯一调用方的退避表为 5s/20s；工厂默认值仅用于测试与未指定调用方。
  factory AgentClient.sideChannel({
    List<Duration> retryDelays = const [
      Duration(milliseconds: 400),
      Duration(milliseconds: 800)
    ],
    Dio? dio,
    Future<void> Function(Duration)? sleep,
  }) =>
      AgentClient(
        baseUrl: AppConfig.plusBaseUrl,
        apiKey: AppConfig.defaultJudgeKey,
        model: AppConfig.plusModel,
        retryDelays: retryDelays,
        dio: dio,
        sleep: sleep ?? Future.delayed,
        thinking: false,
      );

  /// 测试接缝：在首请求前设置，装到真实 Dio 上；base URL、Options、
  /// ResponseType.stream 与重试语义全部保持真实值。
  @visibleForTesting
  HttpClientAdapter? debugHttpClientAdapter;

  /// 本轮唯一在飞请求 token（A2-3）：只作用于对话请求；会话命名走独立实例。
  CancelToken? _activeToken;

  /// 停止本轮对话请求（A2-3）：不打印、不抛，取消异常由 streamChat 映射。
  void cancelCurrentRequest() => _activeToken?.cancel('assistant stopped');

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    final token = CancelToken();
    _activeToken = token;
    // async* 的 yield* 会把子流异常直接透传（外层 catch 接不到），
    // 故在此用 await for 逐事件转发，才能对最终 DioException 做结构化包装。
    try {
      await for (final ev in _streamChat(messages, tools, token)) {
        yield ev;
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode ?? 0;
      // 429 只读错误码（复用 400 签名读法，4 KiB 上限）；码只进 errorCode
      // 与调试日志，响应体正文绝不进异常字段/日志/消息。
      final carried = error.requestOptions.extra['agentErrorCode'];
      // FIX-1214：400 业务码与风控签名共用一次响应体读取（stream 只能听一次）；
      // 429 维持既有路径：_once 已读码并挂在 extra 上，未读到才在此补读。
      // 400 的码只进调试日志，不进 errorCode/异常字段/用户消息。
      bool filter = false;
      String? parsedCode;
      if (status == 400) {
        final text = await _readErrorBodyText(error.response?.data);
        if (text != null) {
          filter = _textHasContentFilterSignature(text);
          // 风控 400 沿用既有映射，码不进日志；非风控才记调试码。
          if (!filter && kDebugMode) parsedCode = _codeFromErrorText(text);
        }
      } else if (status == 429) {
        parsedCode = carried is String
            ? carried
            : await _readErrorBodyText(error.response?.data).then(
                (t) => t == null ? null : _codeFromErrorText(t));
      }
      if (kDebugMode) {
        debugPrint('[agent-http] DioException type=${error.type} status=$status '
            'body=truncated,not-read'
            '${parsedCode != null ? ' code=$parsedCode' : ''}');
      }
      String? errorCode;
      if (filter) {
        errorCode = kContentFilterCode;
      } else {
        errorCode = switch (error.type) {
          DioExceptionType.connectionError => 'CONNECTION_ERROR',
          DioExceptionType.connectionTimeout => 'CONNECTION_TIMEOUT',
          DioExceptionType.receiveTimeout => 'RECEIVE_TIMEOUT',
          DioExceptionType.sendTimeout => 'SEND_TIMEOUT',
          DioExceptionType.badResponse => 'BAD_RESPONSE',
          DioExceptionType.cancel => 'CANCELLED',
          DioExceptionType.badCertificate => 'BAD_CERTIFICATE',
          DioExceptionType.transformTimeout => 'TRANSFORM_TIMEOUT',
          DioExceptionType.unknown => 'UNKNOWN',
        };
        if (status == 429 && parsedCode is String && parsedCode.isNotEmpty) {
          errorCode = parsedCode;
        }
      }
      throw AgentApiException('请求失败',
          statusCode: status == 0 ? null : status, errorCode: errorCode);
    } finally {
      // 只清自己的 token：新请求已接管时不得误清（A2-3）。
      if (identical(_activeToken, token)) _activeToken = null;
    }
  }

  Stream<AgentStreamEvent> _streamChat(
    List<WireMessage> messages,
    List<Map<String, Object?>> tools,
    CancelToken token,
  ) async* {
    // 接缝在首请求前安装，base URL/Options/流式 responseType 保持真实值。
    final adapter = debugHttpClientAdapter;
    if (adapter != null) _dio.httpClientAdapter = adapter;
    // ponytail: 已吐首事件后不重试（半途流重放会重复内容）
    var emitted = false;
    final maxAttempt = retryDelays.length;
    for (var attempt = 0; attempt <= maxAttempt; attempt++) {
      if (attempt > 0) {
        await sleep(retryDelays[attempt - 1]);
      }
      try {
        // 不用 yield*：Dart 的 yield* 会把子流 error 直接透传，外层 catch
        // 接不到（实测），重试环恒死。await for 逐事件转发保持流式语义。
        await for (final ev in _once(messages, tools, () => emitted = true, token)) {
          yield ev;
        }
        return;
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel || token.isCancelled) rethrow;
        final status = e.response?.statusCode ?? 0;
        String? code;
        if (status == 429) {
          final text = await _readErrorBodyText(e.response?.data,
              cap: kHttpErrorCodeBodyCap);
          code = text == null ? null : _codeFromErrorText(text);
          // 标记已读（含空串=读不出），外层直接复用，避免二次 listen。
          e.requestOptions.extra['agentErrorCode'] = code ?? '';
        }
        final retryable = !emitted &&
            code != '1113' && // 余额/资源包耗尽等不出恢复，不做限流退避
            (e.type == DioExceptionType.connectionError ||
                e.type == DioExceptionType.connectionTimeout ||
                e.type == DioExceptionType.receiveTimeout ||
                status == 429 ||
                status >= 500);
        if (retryable && attempt < 2 && kDebugMode) {
          debugPrint('[agent-http] retry attempt=${attempt + 1}');
        }
        if (!retryable || attempt == maxAttempt) rethrow;
      }
    }
  }

  Stream<AgentStreamEvent> _once(List<WireMessage> messages,
      List<Map<String, Object?>> tools, void Function() markEmitted,
      CancelToken token) async* {
    if (kDebugMode) {
      debugPrint(
          '[agent-http] POST model=$_model msgs=${messages.length} tools=${tools.length}');
    }
    final data = <String, Object?>{
      'model': _model,
      'messages': messages,
      // 空 tools（命名等一次性请求）省键——智谱对空数组+auto 可能拒
      if (tools.isNotEmpty) ...{
        'tools': tools,
        'tool_choice': 'auto',
      },
      if (thinking) ...{
        'reasoning_effort': 'low', // 用户拍板 low（2026-10-03）
        'thinking': {'type': 'enabled'},
      } else ...{
        'enable_thinking': false,
      },
      'max_tokens': AppConfig.agentMaxTokens,
      'stream': true,
    };
    if (kDebugMode) {
      debugPrint('[agent-http] POST bytes=${utf8.encode(jsonEncode(data)).length}');
    }
    final clock = Stopwatch()..start();
    final Response<ResponseBody> resp;
    try {
      resp = await _dio.post<ResponseBody>(
        _baseUrl,
        options: Options(
          headers: {
            'Authorization': 'Bearer $_apiKey',
            'Content-Type': 'application/json',
          },
          responseType: ResponseType.stream,
        ),
        cancelToken: token,
        data: data,
      ).timeout(connectGuard);
    } on TimeoutException {
      throw const AgentNetworkTimeout();
    }
    var firstEventLogged = false;
    final body = resp.data as ResponseBody;
    final acc = SseAccumulator();
    // P1-7：整体超时保护（3 分钟），防止缓慢流悬挂
    final stream = sseDataLines(body.stream).timeout(
      const Duration(minutes: 3),
      onTimeout: (sink) {
        sink.add(kSseDone); // 触发 finish 兜底
        sink.close();
      },
    );
    await for (final line in stream) {
      if (line == kSseDone) {
        if (kDebugMode) {
          debugPrint('[agent-http] stream-end ms=${clock.elapsedMilliseconds}');
        }
        yield AgentStreamEvent(done: acc.finish());
        return;
      }
      final ev = acc.feed(line);
      if (ev == null) continue;
      if (!firstEventLogged) {
        firstEventLogged = true;
        if (kDebugMode) {
          debugPrint('[agent-http] first-event ms=${clock.elapsedMilliseconds}');
        }
      }
      markEmitted();
      yield ev;
    }
    // 流自然结束无 [DONE]：按完成兜底
    if (kDebugMode) {
      debugPrint('[agent-http] stream-end ms=${clock.elapsedMilliseconds}');
    }
    markEmitted();
    yield AgentStreamEvent(done: acc.finish());
  }
}
