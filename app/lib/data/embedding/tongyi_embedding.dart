/// tongyi-embedding-vision-plus 客户端（2026-09-19 换模：MaaS 托管，
/// 替代自部署 WeMM FC）。
///
/// 协议（2026-09-19 探针实测）：
/// - 图/文同端点：POST [AppConfig.tongyiUrl]
///     {"model": "tongyi-embedding-vision-plus",
///      "input": {"contents": [{"image": "data:image/jpeg;base64,..."},
///                             {"text": "..."}]}}
/// - 响应：{"output": {"embeddings": [{"index":0,"embedding":[...1152]}]}}
/// - 批量原生（单调用多条目，图 16/批实测）；base64 data URI 直收；
///   吞吐 ~3.9 图/s（WeMM FC 1.3）；托管无冷启动。
/// - 批级失败逐张隔离（单张毒图不拖累整批）；4xx(非 429) 立即抛出；
///   5xx/网络退避重试 AppConfig.embedMaxRetries 次。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import 'embedding_client.dart';

class TongyiEmbeddingClient implements EmbeddingClient {
  TongyiEmbeddingClient({String? apiKey, Dio? dio, int? batchConcurrency})
      : _apiKey = apiKey ?? AppConfig.tongyiKey,
        _dio = dio ??
            Dio(BaseOptions(
              baseUrl: AppConfig.tongyiUrl,
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 60),
            )),
        _batchConcurrency = batchConcurrency ?? AppConfig.embedBatchConcurrency;

  final String _apiKey;
  final Dio _dio;
  final int _batchConcurrency;

  /// 释放 Dio 客户端资源。
  void dispose() {
    _dio.close();
  }

  Map<String, String> get _headers => {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
      };

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async {
    final todo = items.where((it) => !doneIds.contains(it.photoId)).toList();
    final total = todo.length;
    if (total == 0) return const [];
    final batches = <List<({String photoId, File thumb})>>[
      for (var i = 0; i < todo.length; i += AppConfig.embedBatchN)
        todo.sublist(i, math.min(i + AppConfig.embedBatchN, todo.length)),
    ];
    var done = 0;
    final failed = <String>[];
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        final bi = cursor++;
        if (bi >= batches.length) return;
        final batch = batches[bi];
        try {
          final resultMap = await _embedImages(batch);
          for (final it in batch) {
            final vec = resultMap[it.photoId];
            if (vec != null) {
              onResult(EmbeddingResult(photoId: it.photoId, vector: vec));
            } else {
              // Skipped due to size limit
              failed.add(it.photoId);
            }
          }
        } catch (e) {
          // 批级失败：逐张隔离（单张毒图不拖累整批）。
          debugPrint(
              '[album-tongyi] batch#$bi 失败（${batch.length} 张）逐张重试: $e');
          for (final it in batch) {
            try {
              final resultMap = await _embedImages([it]);
              final vec = resultMap[it.photoId];
              if (vec != null) {
                onResult(EmbeddingResult(photoId: it.photoId, vector: vec));
              } else {
                failed.add(it.photoId);
              }
            } catch (e2) {
              if (failed.length < 3) {
                debugPrint('[album-tongyi] ERR ${it.photoId}: $e2');
              }
              failed.add(it.photoId);
            }
          }
        }
        done += batch.length;
        onProgress?.call(done, total);
      }
    }

    await Future.wait(List.generate(
        math.min(_batchConcurrency, batches.length), (_) => worker()));
    return failed;
  }

  /// 一次调用嵌一批图（读文件 → base64 data URI → 带重试请求 → N 向量）。
  /// Returns a map of photoId → vector for items that were successfully processed.
  /// Items skipped (e.g., >1MB) are not included in the result.
  Future<Map<String, Float32List>> _embedImages(
      List<({String photoId, File thumb})> batch) async {
    const maxBytes = 1024 * 1024; // 1MB 阈值
    final validItems = <({String photoId, File thumb})>[];
    for (final it in batch) {
      final len = await it.thumb.length();
      if (len > maxBytes) {
        debugPrint('[tongyi] WARN ${it.photoId}: thumb ${len}B > 1MB，跳过');
        continue; // 跳过超大缩略图，保留批次继续
      }
      validItems.add(it);
    }
    // 若全部跳过，返回空 map
    if (validItems.isEmpty) {
      return const {};
    }
    final contents = <Object?>[
      for (final it in validItems)
        {
          'image': 'data:image/jpeg;base64,'
              '${base64Encode(await it.thumb.readAsBytes())}',
        },
    ];
    final vecs = await _call(contents);
    if (vecs.length != validItems.length) {
      throw StateError(
          'tongyi batch returned ${vecs.length} for ${validItems.length}');
    }
    return {
      for (var i = 0; i < validItems.length; i++)
        validItems[i].photoId: vecs[i],
    };
  }

  @override
  Future<Float32List> embedOne(File thumb) async {
    final resultMap = await _embedImages([(photoId: 'single', thumb: thumb)]);
    return resultMap.values.single;
  }

  @override
  Future<Float32List> embedText(String text) async {
    final vecs = await _call([
      {'text': text}
    ]);
    return vecs.single;
  }

  /// 批量文本（事件索引重建：67 条从逐条串行 ~1-3 分钟降至数秒）。
  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async {
    final out = <Float32List>[];
    for (var i = 0; i < texts.length; i += AppConfig.embedBatchN) {
      final chunk =
          texts.sublist(i, math.min(i + AppConfig.embedBatchN, texts.length));
      out.addAll(await _call([for (final t in chunk) {'text': t}]));
    }
    return out;
  }

  /// POST contents → 解析 embedding 列表（带重试；4xx 非 429 立即抛）。
  Future<List<Float32List>> _call(List<Object?> contents) async {
    Object? lastErr;
    for (var attempt = 0; attempt < AppConfig.embedMaxRetries; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(
            Duration(seconds: 1 << math.min(attempt - 1, 3)));
      }
      try {
        final resp = await _dio.post<Object>(
          '',
          options: Options(headers: _headers),
          data: {
            'model': AppConfig.tongyiModelName,
            'input': {'contents': contents},
          },
        );
        return _parseEmbeddings(resp.data);
      } on DioException catch (e) {
        lastErr = e;
        final status = e.response?.statusCode ?? 0;
        // MaaS 偶发以 400 回服务端内部异常（2026-10-17 实证 "get feature
        // error: …" 按请求随机、内容无关）——签名命中视同瞬态走下方重试；
        // 其余 4xx 非 429 仍立即抛（真参数错误不重试）。
        final transient = status == 400 &&
            (e.response?.data?.toString() ?? '').contains('get feature error');
        if (status >= 400 && status < 500 && status != 429 && !transient) {
          rethrow;
        }
      } catch (e) {
        lastErr = e;
      }
    }
    throw StateError('tongyi embedding failed after retries: $lastErr');
  }

  /// 解析 {"output":{"embeddings":[{"embedding":[...]}]}}；逐条校验维度。
  List<Float32List> _parseEmbeddings(Object? body) {
    final output =
        (body as Map<String, Object?>)['output'] as Map<String, Object?>?;
    final list = output?['embeddings'] as List?;
    if (list == null || list.isEmpty) {
      throw StateError('tongyi response shape unexpected: ${body.runtimeType}');
    }
    final out = <Float32List>[];
    for (final e in list) {
      final emb = (e as Map<String, Object?>)['embedding'] as List;
      if (emb.length != AppConfig.embeddingDim) {
        throw StateError(
            'dim mismatch: ${emb.length} != ${AppConfig.embeddingDim}');
      }
      final v =
          Float32List.fromList([for (final e in emb) (e as num).toDouble()]);
      out.add(v);
    }
    return out;
  }
}
