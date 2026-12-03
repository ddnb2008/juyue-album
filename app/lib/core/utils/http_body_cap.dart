/// 有界读 HTTP 响应体（安全批次 1 m5，2026-12-01）。
///
/// 从 baidu_cloud_ocr_service._joinCapped 上提（#361/#363）：流式逐块累计，
/// 超限即停止累计、排空连接并抛 StateError，替代无界 join——供两个
/// HttpClient 路径（enrich 成功/错误体、baidu OCR 三处响应）共用。
/// 超限后只排空 5 秒（防恶意服务端永不结束），正常读完由调用方 timeout 兜底。
/// 不覆盖 tongyi 的 Dio 路径：瞬态 400 签名判定依赖完整 body。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 读满响应体，超过 [maxBytes] 时排空连接后抛 StateError。
///
/// [truncateOnOverflow] 用于错误体：超限后保留前 [maxBytes] 字节正常返回
/// （enrich 再把字符串截到 200 字符），保留 statusCode 表达真因；成功体
/// 与 OCR 路径保持默认抛 StateError 的严格语义。
///
/// 单订阅流不能在 `await for` 之后再次 `drain()`（第二次监听必抛
/// "Stream has already been listened to"），故全程一条订阅：超限后置
/// [overflow] 不再累计、保留订阅排空、5 秒窗口后取消。
Future<String> readBodyCapped(HttpClientResponse resp,
    {required int maxBytes, bool truncateOnOverflow = false}) async {
  final builder = BytesBuilder(copy: false);
  var overflow = false;
  var truncated = false;
  final done = Completer<void>();
  Timer? drainTimer;
  late final StreamSubscription<List<int>> sub;
  void finish() {
    drainTimer?.cancel();
    if (!done.isCompleted) done.complete();
  }

  sub = resp.listen(
    (chunk) {
      if (overflow) return; // 超限后只排空，不再累计
      if (builder.length + chunk.length > maxBytes) {
        overflow = true;
        if (truncateOnOverflow) {
          truncated = true;
          final keep = maxBytes - builder.length;
          if (keep > 0) builder.add(Uint8List.fromList(chunk.sublist(0, keep)));
        } else {
          builder.clear(); // 严格模式：立即释放，阻断堆增长
        }
        drainTimer = Timer(const Duration(seconds: 5), () {
          sub.cancel().then((_) => finish(), onError: (Object _) => finish());
        });
        return;
      }
      builder.add(chunk);
    },
    onDone: finish,
    onError: (Object e, StackTrace st) {
      if (!done.isCompleted) done.completeError(e, st);
    },
    cancelOnError: true,
  );
  await done.future;
  if (overflow && !truncated) {
    throw StateError('响应体超限（>$maxBytes 字节）');
  }
  return utf8.decode(builder.takeBytes(), allowMalformed: true);
}
