/// 百度 AI Studio PP-OCRv6 云端 OCR（疑难池可选，默认关）。
///
/// 协议（2026-09-13 实测）：POST /api/v2/ocr/jobs multipart（file+model）
/// → 轮询 GET /jobs/{id}（1.5s 间隔）→ done 后拉 resultUrl.jsonUrl 的
/// JSONL。单图端到端 2-5s。额度：每日 2 万页免费，超额 429。
///
/// 密度：prunedResult.dt_polys 四角多边形 / 图面积（与 P0 同式）。
/// 疑难池语义：只对本地（paddle native）低置信（meanScore<0.6）或
/// 0 文本的图复读，结果覆盖 ocr_meta（source='paddle_cloud' 可对账）。
/// 隐私注记（#81 勘误，2026-11-30 再勘正）：调用方只传缩略图（疑难池仅限
/// 有缩略图的图，m4 后本地档不出网），本类整读所给文件字节上传
/// （readAsBytes），不做缩图；[maxSideLen] 形参保留为调用方语义提示。
/// 客户端级缩图需引入图像解码/重编码，属设计变更未立项。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/utils/http_body_cap.dart';
import 'ocr_service.dart';

class BaiduCloudOcrService implements OcrService {
  BaiduCloudOcrService();

  /// recognize 整体硬上界（#306）：单请求各有 30-60s 超时，但 20 轮轮询
  /// ×(1.5s 间隔+30s 请求) 最坏 ~10 分钟无总界——疑难池调用方在 enrich
  /// worker 内，一个慢 job 长期占位。超时按既有 failed 契约降级。
  static const _recognizeOverallTimeout = Duration(seconds: 120);

  /// 响应体读入上限（#363）：resultUrl JSONL 为服务端可控内容，无界
  /// join 是与上传侧同类的 OOM 面；4MB 对单图 OCR JSONL 数量级富余。
  static const _maxResponseBodyBytes = 4 << 20;

  /// rec_texts 块数上限（#363）：异常/被投喂响应的块数无界放大下游
  /// 面积累加与文本拼接；正常页面数十块，1000 已远超真图。
  static const _maxOcrBlocks = 1000;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30);

  /// 云端识别缩略图（疑难池）。返回 failed 表示云端不可用/超配额/整体
  /// 超时（#306），调用方保留本地低置信结果。
  @override
  Future<OcrResult> recognize(File image,
      {required int width, required int height, int maxSideLen = 960}) {
    return _recognize(image, width: width, height: height)
        .timeout(_recognizeOverallTimeout,
            onTimeout: () => const OcrResult(
                text: '',
                density: 0,
                nBlocks: 0,
                status: 'failed',
                source: 'paddle_cloud'));
  }

  Future<OcrResult> _recognize(File image,
      {required int width, required int height}) async {
    try {
      final bytes = await image.readAsBytes();
      final boundary = 'dsh${DateTime.now().millisecondsSinceEpoch}';
      final opt = jsonEncode({
        'useDocOrientationClassify': false,
        'useDocUnwarping': false,
        'useTextlineOrientation': false,
      });
      // 提交 job
      final jobId = await _postJob(bytes, opt, boundary);
      if (jobId == null) {
        return const OcrResult(
            text: '', density: 0, nBlocks: 0, status: 'failed', source: 'paddle_cloud');
      }
      // 轮询有界 20×1.5s；放弃时服务端 job 成孤儿、下轮疑难池会重新提交新 job
      // ——审查定案（full-review-network.md 低优先）接受此代价，勿在此加重试/缓存。
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        final res = await _pollJob(jobId);
        if (res == null) break;
        final state = res['state'] as String?;
        if (state == 'done') {
          final jsonUrl = ((res['resultUrl'] as Map?)?['jsonUrl'] ?? '') as String;
          if (jsonUrl.isEmpty) break;
          return await _fetchResult(jsonUrl, width: width, height: height);
        }
        if (state == 'failed') break;
      }
      return const OcrResult(
          text: '', density: 0, nBlocks: 0, status: 'failed', source: 'paddle_cloud');
    } catch (_) {
      return const OcrResult(
          text: '', density: 0, nBlocks: 0, status: 'failed', source: 'paddle_cloud');
    }
  }

  /// 有界读响应体（#363）：委托共享 [readBodyCapped]；上限由
  /// [_maxResponseBodyBytes] 给，异常文案与三处调用点契约不变。
  Future<String> _joinCapped(HttpClientResponse resp) =>
      readBodyCapped(resp, maxBytes: _maxResponseBodyBytes);

  Future<String?> _postJob(List<int> bytes, String opt, String boundary) async {
    final req = await _client.postUrl(Uri.parse(AppConfig.baiduOcrJobUrl));
    req.headers.set('Authorization', 'bearer ${AppConfig.baiduOcrToken}');
    req.headers.set('Content-Type', 'multipart/form-data; boundary=$boundary');
    // 分片流式（enrich_client idiom；OOM 复盘禁拼 growable int list），
    // 部件序/头部不变，线上字节与旧 spread 拼接逐字节同。
    req.add(utf8.encode('--$boundary\r\nContent-Disposition: form-data; '
        'name="model"\r\n\r\nPP-OCRv6\r\n'));
    req.add(utf8.encode('--$boundary\r\nContent-Disposition: form-data; '
        'name="optionalPayload"\r\n\r\n$opt\r\n'));
    req.add(utf8.encode('--$boundary\r\nContent-Disposition: form-data; '
        'name="file"; filename="t.jpg"\r\nContent-Type: '
        'image/jpeg\r\n\r\n'));
    req.add(bytes);
    req.add(utf8.encode('\r\n--$boundary--\r\n'));
    final resp = await req.close().timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      await resp.drain<void>().timeout(const Duration(seconds: 15), onTimeout: () {});
      return null; // 429 超配额/鉴权失败
    }
    final txt = await _joinCapped(resp).timeout(const Duration(seconds: 30));
    final data = (jsonDecode(txt) as Map)['data'] as Map?;
    return data?['jobId'] as String?;
  }

  Future<Map?> _pollJob(String jobId) async {
    final req = await _client.getUrl(
        Uri.parse('${AppConfig.baiduOcrJobUrl}/$jobId'));
    req.headers.set('Authorization', 'bearer ${AppConfig.baiduOcrToken}');
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      await resp.drain<void>().timeout(const Duration(seconds: 15), onTimeout: () {});
      return null;
    }
    final txt = await _joinCapped(resp).timeout(const Duration(seconds: 30));
    return (jsonDecode(txt) as Map)['data'] as Map?;
  }

  Future<OcrResult> _fetchResult(String jsonUrl,
      {required int width, required int height}) async {
    final req = await _client.getUrl(Uri.parse(jsonUrl));
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      await resp.drain<void>().timeout(const Duration(seconds: 15), onTimeout: () {});
      throw StateError('jsonUrl 拉取失败');
    }
    final txt = await _joinCapped(resp).timeout(const Duration(seconds: 30));
    final firstLine = txt.trim().split('\n').first;
    final result =
        ((jsonDecode(firstLine) as Map)['result'] as Map)['ocrResults'] as List;
    if (result.isEmpty) {
      throw StateError('ocrResults 空');
    }
    final pruned = result.first['prunedResult'] as Map;
    // #363：块数钳上限——poly 面积累加/文本拼接的下游循环随块数线性走。
    final texts = (pruned['rec_texts'] as List)
        .cast<String>()
        .take(_maxOcrBlocks)
        .toList();
    final scores = (pruned['rec_scores'] as List)
        .map((e) => (e as num).toDouble())
        .toList();
    final polys = (pruned['dt_polys'] as List)
        .map((p) => (p as List)
            .map((pt) => [(pt[0] as num).toDouble(), (pt[1] as num).toDouble()])
            .toList())
        .toList();
    var area = 0.0;
    for (final poly in polys) {
      area += quadAreaOf(poly);
    }
    final imgArea = (width * height).toDouble();
    final density = imgArea > 0 ? (area / imgArea).clamp(0.0, 1.0) : 0.0;
    final meanScore =
        scores.isEmpty ? 0.0 : scores.reduce((a, b) => a + b) / scores.length;
    return OcrResult(
      text: texts.join('\n'),
      density: density,
      nBlocks: texts.length,
      status: 'done',
      source: 'paddle_cloud',
      meanScore: meanScore,
    );
  }

  @override
  void close() => _client.close();
}