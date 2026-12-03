/// DashScope text-embedding-v3 客户端（检索 v18 OCR 文本通道）。
///
/// 双空间架构（P0 2026-09-06）：视觉通道 doubao（图文同空间），
/// OCR 文本通道 v3——文档子类区分大幅优于 doubao（P0 同池评估：
/// 课表 21/29/40 名→0/1/2 名，笔记 37-40 名→13-23 名；qwen3.7-flash
/// 有内容触发的服务端卡死不可用，v3 稳定 657 chunk 0 失败）。
///
/// 协议：OpenAI 兼容 /embeddings，input 为字符串数组（可批量），
/// 1024 维。失败重试 3 次指数退避。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/config/app_config.dart';

class TextEmbV3Client {
  TextEmbV3Client({
    required this.apiKey,
    Dio? dio,
  }) : _dio = dio ??
            Dio(BaseOptions(
              baseUrl: AppConfig.textEmbUrl,
              connectTimeout: const Duration(seconds: 30),
              receiveTimeout: const Duration(seconds: 30),
            ));

  final String apiKey;
  final Dio _dio;

  /// 批量文本嵌入（DashScope v3 支持批量 input）。
  Future<List<Float32List>> embedBatch(List<String> texts) async {
    Object? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(
          Duration(seconds: 1 << math.min(attempt - 1, 2)),
        );
      }
      try {
        final resp = await _dio.post<Object>(
          '',
          options: Options(headers: {
            'Authorization': 'Bearer $apiKey',
            'Content-Type': 'application/json',
          }),
          data: {
            'model': AppConfig.textEmbModel,
            'input': texts,
          },
        );
        final data = (resp.data as Map<String, Object?>)['data'] as List;
        final out = <Float32List>[];
        for (final d in data) {
          final emb =
              ((d as Map<String, Object?>)['embedding'] as List).cast<num>();
          if (emb.length != 1024) {
            throw StateError('v3 embedding dimension mismatch: ${emb.length} != 1024');
          }
          final v = Float32List.fromList([for (final e in emb) e.toDouble()]);
          out.add(v);
        }
        if (out.length != texts.length) {
          throw StateError('batch mismatch: ${out.length}/${texts.length}');
        }
        return out;
      } on DioException catch (e) {
        lastErr = e;
        final status = e.response?.statusCode ?? 0;
        if (status >= 400 && status < 500 && status != 429) rethrow;
      } catch (e) {
        lastErr = e;
      }
    }
    throw StateError('v3 text embedding failed: $lastErr');
  }

  /// 单条（query / 簇名）。
  Future<Float32List> embedOne(String text) =>
      embedBatch([text]).then((l) => l.first);
}
