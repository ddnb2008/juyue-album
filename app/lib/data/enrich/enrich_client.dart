/// 聚合 enrich 服务客户端（2026-09-12）。
///
/// 协议：POST /api/v1/enrich?w=&h&emb_ocr=1&emb_vis=1
///   multipart/form-data: photo_id (string), sha256 (string, 可选),
///   image (bytes)
///   Authorization: Bearer [token]
/// 返回：EnrichResult{tags, top, ocrText, nBlocks, meanScore, density,
///        ocrVec[1024], visualVec[1152], partial[]}
///
/// 超时 120s/req，无重试（pipeline 断点续跑天然幂等）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import '../../core/utils/http_body_cap.dart';

/// 成功响应体上限（安全批次 1 m5）：FC enrich JSON 含两条向量（1024+
/// 1152 维）仍在 4MiB 内富余；超限按 failed 契约处理，杜绝无界 join OOM。
const int kEnrichBodyCap = 4 << 20;

/// 错误体读取上限（m5）：服务端错误文案只需前 200 字符，64KiB 足够；
/// 先有界读入再截 200，避免网关发头后大 body 撑爆堆。
const int kEnrichErrorBodyCap = 64 << 10;

class EnrichFace {
  const EnrichFace({
    required this.bboxMid,
    required this.score,
    required this.vec,
    required this.cropB64,
    required this.eyeRatio,
  });

  final List<double> bboxMid; // [x1, y1, x2, y2] 中图空间
  final double score;
  final List<double> vec; // 512-dim
  final String cropB64;
  final double eyeRatio;
}

class EnrichResult {
  const EnrichResult({
    required this.tags,
    required this.top,
    required this.mainTag,
    required this.ocrText,
    required this.nBlocks,
    required this.meanScore,
    required this.density,
    required this.ocrVec,
    required this.visualVec,
    required this.partial,
    this.faces = const [],
  });

  final List<List<dynamic>> tags; // [[tag, score], ...]（ram 词表，WeMM 产物）
  final String? top;
  final int? mainTag; // 0-7（8 锚 argmax，聚合 FC 算）
  final String ocrText;
  final int nBlocks;
  final double meanScore;
  final double density;
  final Float32List? ocrVec; // 1024-dim
  final Float32List? visualVec; // 1152-dim（tongyi, FC 视觉泳道 2026-09-23）
  final List<String> partial; // ['ocr:...', 'wemm:...', 'anchor:...']
  final List<EnrichFace> faces; // 中图空间 bbox，默认空
}

/// enrich 服务端错误分类（2026-11-10 T15/E15）：此前所有非 200 都抛同一个
/// HttpException，429（限流/配额）与 400（参数错）无法区分——补扫轮会把
/// 同一批失败项立刻重打，撞在限流窗口上继续烧配额。
class EnrichHttpException implements Exception {
  EnrichHttpException({
    required this.statusCode,
    required this.body,
    this.retryAfter,
  });

  final int statusCode;
  final String body;

  /// 服务端 Retry-After（解析失败为 null）。
  final Duration? retryAfter;

  /// 429=限流；5xx=上游瞬态。两者都值得稍后重试，其余 4xx 是请求本身错了。
  bool get isRateLimited => statusCode == 429;
  bool get isTransient => statusCode >= 500 || statusCode == 429;

  @override
  String toString() => 'enrich HTTP $statusCode: $body';
}

/// Retry-After 双形态解析（RFC 7231）：delta-seconds 直取；HTTP-date 与
/// 当前时刻求差（过期时间戳=服务端语义「立即可重试」，钳到 0）。解析
/// 失败返回 null，调用方按无 Retry-After 处理。
Duration? parseRetryAfter(String? value) {
  if (value == null || value.isEmpty) return null;
  final secs = int.tryParse(value.trim());
  if (secs != null) return Duration(seconds: secs);
  try {
    final at = HttpDate.parse(value.trim());
    final d = at.difference(DateTime.now());
    return d.isNegative ? Duration.zero : d;
  } catch (_) {
    // HttpDate.parse 抛 HttpException（非 FormatException）；任何解析
    // 失败一律按无 Retry-After 处理。
    return null;
  }
}

class EnrichClient {
  EnrichClient({
    String? url,
    String? token,
    Duration? timeout,
  })  : _url = url ?? AppConfig.enrichUrl,
        _token = token ?? AppConfig.enrichToken,
        _timeout = timeout ?? const Duration(seconds: AppConfig.enrichTimeout);

  final String _url;
  final String _token;
  final Duration _timeout;

  /// 共享连接池（2026-09-17 OOM 修复附带）：旧版每请求 new 一个
  /// HttpClient，515 个实例各自持有 socket/连接状态直到 idle 超时，
  /// 叠加 FD 与内存压力。进程内单例复用。
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  /// HTTP core: POST multipart, return raw JSON string.
  /// Shared by enrichOne (parse on main) and enrichOneRaw (for isolate parse).
  /// 内存（2026-09-17 真机 OOM 三轮修复终版）：① 禁止拼 `List<int>`
  /// multipart（growable int list 8B/元素）；② 禁止多 MB 原图直传——
  /// 慢上联下 dart:io 内部缓冲 16→64MB growable 扩容堆积，撑爆
  /// ~115MB Dart 堆（真机 127 张后全灭）且单张上传 14s+。上传域定为
  /// P0 既定口径的 1280 中图后，此处 req.add 即安全（≤~500KB）。
  Future<String> _postForJson({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    final boundary = '----enrich${DateTime.now().microsecondsSinceEpoch}';
    // sha256（2026-10-16）：服务端 enrich FC 以 sha 为结果缓存键（查/写
    // 全在服务端）。置于 photo_id 部件之后、image 之前；null 时整段不
    // 插入——请求体与旧格式字节级一致（旧 FC 忽略未知字段，双向兼容）。
    final pre = utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="photo_id"\r\n\r\n'
        '$photoId\r\n'
        '${sha256 != null ? '--$boundary\r\n'
            'Content-Disposition: form-data; name="sha256"\r\n\r\n'
            '$sha256\r\n' : ''}'
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="image"; filename="img.jpg"\r\n'
        'Content-Type: image/jpeg\r\n\r\n');
    final post = utf8.encode('\r\n--$boundary--\r\n');

    final req = await _http.postUrl(enrichUri(_url, width, height));
    req.headers.set('Authorization', 'Bearer $_token');
    req.headers.set('Content-Type', 'multipart/form-data; boundary=$boundary');
    req.headers.contentLength = pre.length + uploadBytes.length + post.length;
    req.add(pre);
    req.add(uploadBytes);
    req.add(post);

    final resp = await req.close().timeout(_timeout);
    if (resp.statusCode != 200) {
      // 错误体读取同样要有界（网络镜 F3，2026-11-10）：此前只有成功路径
      // 的 join 带 timeout，错误路径裸 join——网关发出 429/500 头后 body
      // 挂住不关时该 worker 永不返回也不抛，48 个 worker 逐个卡死后
      // enrich 阶段无限挂起（watchdog 只打日志不中断），只能杀进程。
      // 错误体读满 64KiB 即止（超限不抛：statusCode 才是真因）；按既有
      // 契约截 200 字符。读不到 body / 读超时同样降级空串（F3 原语义）。
      final errBody = await readBodyCapped(resp,
              maxBytes: kEnrichErrorBodyCap, truncateOnOverflow: true)
          .timeout(_timeout, onTimeout: () => '');
      throw EnrichHttpException(
          statusCode: resp.statusCode,
          body: errBody.substring(0, errBody.length > 200 ? 200 : errBody.length),
          retryAfter: parseRetryAfter(
              resp.headers.value(HttpHeaders.retryAfterHeader)));
    }
    return readBodyCapped(resp, maxBytes: kEnrichBodyCap).timeout(_timeout);
  }

  /// 单图 enrich：HTTP + parse on main isolate.
  /// 上传**中图字节**（调用方保证 ≤~500KB，见
  /// EnrichController._uploadBytesFor 的 1280 压缩），返回全数据。
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    final jsonStr = await _postForJson(
      photoId: photoId,
      sha256: sha256,
      uploadBytes: uploadBytes,
      width: width,
      height: height,
    );
    return parseEnrichResponse(jsonStr);
  }

  /// 单图 enrich：HTTP on main isolate, return raw JSON.
  /// Caller can parse in isolate via parseEnrichResponseIsolated.
  Future<String> enrichOneRaw({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    return _postForJson(
      photoId: photoId,
      sha256: sha256,
      uploadBytes: uploadBytes,
      width: width,
      height: height,
    );
  }

  /// 解析 enrich 响应 JSON（纯函数，无 I/O）——2026-11-15 提取供 isolate
  /// 共享：主 isolate 与后台 isolate 走同一解析路径，字节级一致。
  static EnrichResult parseEnrichResponse(String jsonStr) {
    final d = jsonDecode(jsonStr) as Map<String, dynamic>;
    if (d['ok'] != true) {
      throw Exception('enrich failed: ${d['error']}');
    }

    // #288 残余（2026-11-13）：cast 是惰性视图——非 List 标量元素
    // （num/bool/字符串）会在消费端迭代时才抛 TypeError（enrich_controller
    // 的 BEGIN 事务内抛错=整段回滚四表）。解析期先拒收非 List 元素，
    // 产出真 List；List 形状但内元素错位的仍由消费端形状护栏逐项跳过。
    final tags = <List<dynamic>>[
      for (final t in (d['tags'] as List?) ?? const [])
        if (t is List) t,
    ];
    final top = d['top'] as String?;
    final mainTag = d['main_tag'] as int?;
    final ocr = d['ocr'] as Map<String, dynamic>? ?? {};
    final ocrText = ocr['text'] as String? ?? '';
    // n_blocks（计数）消费链在案：经 enrich_controller 写 ocr_meta 后，
    // 由 hasText（ocr_meta_dao）/needsCloudRetry（ocr_service）/
    // textDominantOf（modality_heuristics）消费——**不是**无人消费的死字段。
    // 服务端 additive 的逐块 `blocks` 数组（b4-fc-ideas）则有意不解析、
    // 不入库：App 侧无块级消费面（块级质量门未立项），本地泳道 ocr_meta
    // 自有 n_blocks 计数落库。若日后要接块级质量门，在此解析接线。
    final nBlocks = ocr['n_blocks'] as int? ?? 0;
    final meanScore = (ocr['mean_score'] as num?)?.toDouble() ?? 0.0;
    final density = (ocr['density'] as num?)?.toDouble() ?? 0.0;
    final ocrVecRaw = d['ocr_vec'] as List?;
    final visualVecRaw = d['visual_vec'] as List?;
    final partial = (d['partial'] as List?)?.cast<String>() ?? [];
    final faces = _parseFaces(d['faces']);

    return EnrichResult(
      tags: tags,
      top: top,
      mainTag: mainTag,
      ocrText: ocrText,
      nBlocks: nBlocks,
      meanScore: meanScore,
      density: density,
      ocrVec: ocrVecRaw != null
          ? Float32List.fromList(
              ocrVecRaw.map((n) => (n as num).toDouble()).toList())
          : null,
      visualVec: visualVecRaw != null
          ? Float32List.fromList(
              visualVecRaw.map((n) => (n as num).toDouble()).toList())
          : null,
      partial: partial,
      faces: faces,
    );
  }

  /// 解析响应 faces 字段（容错契约）：
  /// - 缺失或 null → 空列表
  /// - 单脸缺 vec/bbox → 该脸丢弃不抛
  /// - 非 List 元素整体忽略
  static List<EnrichFace> _parseFaces(dynamic raw) {
    if (raw == null) return const [];
    if (raw is! List) return const [];
    final out = <EnrichFace>[];
    for (final item in raw) {
      if (item is! Map<String, dynamic>) continue;
      final bboxRaw = item['bbox'];
      final vecRaw = item['vec'];
      if (bboxRaw is! List || vecRaw is! List) continue;
      if (bboxRaw.length != 4 || vecRaw.length != 512) continue;
      final bbox = bboxRaw.map((n) => (n as num).toDouble()).toList();
      final vec = vecRaw.map((n) => (n as num).toDouble()).toList();
      out.add(EnrichFace(
        bboxMid: bbox,
        score: (item['score'] as num?)?.toDouble() ?? 0.0,
        vec: vec,
        cropB64: item['crop'] as String? ?? '',
        eyeRatio: (item['eye_ratio'] as num?)?.toDouble() ?? 0.0,
      ));
    }
    return out;
  }

  /// 中图空间 bbox → 原图空间（纯函数，无 I/O）。
  /// s = 1280 / max(origW, origH)，midW/midH = round(origW* s)/round(origH*s)
  /// ——与 enrich_controller._uploadBytesFor 压缩公式同式。
  static List<EnrichFace> mapFacesToOriginalSpace(
    List<EnrichFace> faces,
    int origW,
    int origH,
  ) {
    // 零维度坏行守卫（#384）：computeEnrichTodo 放行 width/height=0 的坏行，
    // 0 作除数时 s=Infinity、midW=0、sx=NaN——bbox 全变 NaN 入库。坏行原样
    // 返回中图坐标（face 值可比，重扫补齐维度后下轮自愈）。
    if (faces.isEmpty || origW <= 0 || origH <= 0) return faces;
    final longSide = origW >= origH ? origW : origH;
    final s = 1280.0 / longSide;
    final midW = (origW * s).round();
    final midH = (origH * s).round();
    final sx = origW / midW;
    final sy = origH / midH;
    return faces.map((f) {
      final b = f.bboxMid;
      return EnrichFace(
        bboxMid: [b[0] * sx, b[1] * sy, b[2] * sx, b[3] * sy],
        score: f.score,
        vec: f.vec,
        cropB64: f.cropB64,
        eyeRatio: f.eyeRatio,
      );
    }).toList();
  }

  /// 探活：GET /healthz
  Future<bool> health() async {
    try {
      final uri = Uri.parse(_url.replaceAll('/api/v1/enrich', '/healthz'));
      final req = await _http.getUrl(uri);
      final resp = await req.close().timeout(const Duration(seconds: 5));
      return resp.statusCode == 200;
    } catch (e) {
      debugPrint('[enrich] health check failed: $e');
      return false;
    }
  }

  /// 关闭底层连接池（进程退出或切 legacy 时调用）。
  void close() {
    _http.close();
  }
}

/// enrich 请求 URI（顶层函数便于回归测试）：emb_ocr 必须保持 1——
/// FC 语义是「emb_ocr=0 跳过**整条 OCR 泳道**」（fc_enrich/app.py:401）。
/// emb_vis=1（2026-09-23 恢复）：视觉泳道重开——FC 返回 visual_vec
/// （1152 维 tongyi）随 enrich 一次落库；tags/top/main_tag 为 null，
/// 泳道失败进 partial（'vis:' 前缀）。vectorize 阶段保留为幂等兜底。
Uri enrichUri(String baseUrl, int width, int height) =>
    Uri.parse('$baseUrl?w=$width&h=$height&emb_ocr=1&emb_vis=1');
