/// 模型下载器：dio 流式 GET → 同目录 .tmp → 全量 sha256 → 原子 rename。
///
/// T2：`.tmp` 字节续传——仅 206 + 合法 Content-Range 才追加；200/坏头
/// 一律删 `.tmp` 后真重发无 Range GET（中文日志说明），不伪造续传。
/// D6：.tmp 与目标同目录 + 校验后 rename；消费方按精确文件名查，下载与
/// enrich/OCR 并行不会读到半件。组任务严格顺序单文件。
library;

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'model_asset_store.dart';
import 'model_manifest.dart';

/// 单件下载进度（累计字节）。
class ModelDownloadProgress {
  const ModelDownloadProgress({
    required this.fileName,
    required this.receivedBytes,
    required this.totalBytes,
  });

  final String fileName;
  final int receivedBytes;
  final int totalBytes;

  /// 0.0~1.0（totalBytes 恒为清单记载的精确字节数）。
  double get fraction => totalBytes == 0 ? 0 : receivedBytes / totalBytes;
}

/// sha256 分块转换的终点（package:crypto 未导出 DigestSink）。
class _DigestCapture implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// 只认 206 + `bytes <start>-<end>/<total>`：start 与清单偏移、total 与
/// 清单长度必须逐位相等。缺头/格式不符/200 都按「不支持续传」处理。
bool _isTrustworthyRange(
  Response<ResponseBody> response,
  int offset,
  int sizeBytes,
) {
  if (response.statusCode != 206) return false;
  final header = response.headers.value('Content-Range');
  if (header == null) return false;
  final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(header.trim());
  if (match == null) return false;
  final start = int.tryParse(match.group(1)!);
  final end = int.tryParse(match.group(2)!);
  final total = int.tryParse(match.group(3)!);
  if (start == null || end == null || total == null) return false;
  return start == offset && total == sizeBytes && end >= start && end < total;
}

/// 顺序下载器；dio 可注入（本地 HttpServer 测试不碰真网）。
///
/// S23（对抗审查，2026-11-10）：全库唯一不设超时的 Dio——断流会冻结进度且
/// 永不回调失败。connect 15s / 每 chunk 60s（流空闲即断），并由调用方按
/// 清单 size 在流内做上界拦截（错源把 .tmp 写满）。
///
/// ponytail: 无整文件总超时（仅 per-chunk 60s 空闲）——已知上限。
/// 若服务端每 59s 发 1 字节，连接会永远挂着。修复路径：在 downloadAsset
/// 外层套 Timer 或把 receiveTimeout 改成总时间上限；当前 11 件模型最大
/// 156MB，按 100KB/s 下限约 26 分钟可完成，实际网络远快于此，暂不修。
///
/// ponytail: rename 前无 fsync——进程被杀时已校验的字节可能丢失，
/// 下次启动只清超长/孤儿 .tmp，可续传残片留待下次接着下。
/// 修复路径：File 写完后调 Linux fdatasync（dart:io 未直接暴露，需 FFI）。
class ModelScopeDownloader {
  ModelScopeDownloader({required this.store, Dio? dio})
      : dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 60),
            ));

  final ModelAssetStore store;
  final Dio dio;

  final StreamController<ModelDownloadProgress> _progress =
      StreamController<ModelDownloadProgress>.broadcast();

  /// 进度流（页面订阅即可回显下载中 x%）。
  Stream<ModelDownloadProgress> get progress => _progress.stream;

  bool _busy = false;

  /// 是否有组任务在跑（并发任务会被拒绝，保证严格顺序）。
  bool get isBusy => _busy;

  /// 清扫两目标目录的 .tmp：仅「.tmp >= 清单尺寸」或「文件名不在清单的
  /// 孤儿」按显式 File.deleteSync() 清理；合法半截残片保留供续传。
  void sweepOrphanTemps() {
    final sizes = {for (final asset in modelManifest) asset.fileName: asset.sizeBytes};
    // 各组按自身活跃版本解析（R-F2：单组 v2 不得把另一组根目录排除在清扫外）。
    for (final dir in store.groupDirs()) {
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync()) {
        if (entity is! File || !entity.path.endsWith('.tmp')) continue;
        final name = entity.uri.pathSegments.last;
        final baseName = name.substring(0, name.length - 4);
        final sizeBytes = sizes[baseName];
        if (sizeBytes == null || entity.lengthSync() >= sizeBytes) {
          entity.deleteSync();
        }
      }
    }
  }

  /// 下载整组：先清扫坏残片，再按清单顺序逐件下载；已就绪件跳过。
  Future<void> downloadGroup(
    ModelGroup group, {
    CancelToken? cancelToken,
    String Function(ModelAsset asset)? urlFor,
  }) async {
    _beginTask();
    try {
      sweepOrphanTemps();
      for (final asset in assetsFor(group)) {
        if (store.statusOf(asset).isReady) continue;
        await downloadAsset(
          asset,
          cancelToken: cancelToken,
          url: urlFor?.call(asset),
          sweepOrphans: false,
        );
      }
    } finally {
      _busy = false;
    }
  }

  /// 下载单件。[url] 仅作测试注入；[sweepOrphans] 关给组任务复用（组已扫过）。
  Future<void> downloadAsset(
    ModelAsset asset, {
    CancelToken? cancelToken,
    String? url,
    bool sweepOrphans = true,
  }) async {
    if (sweepOrphans) {
      _beginTask();
    }
    try {
      if (sweepOrphans) sweepOrphanTemps();
      if (store.statusOf(asset).isReady) return;

      final target = store.fileFor(asset);
      // 目标父目录经 store 单一解析点建好：v1 根路径兼容不变，v>=2 落组版本目录。
      target.parent.createSync(recursive: true);
      final tmp = File('${target.path}.tmp');
      try {
        var prefixBytes = tmp.existsSync() ? await tmp.length() : 0;
        if (prefixBytes >= asset.sizeBytes && tmp.existsSync()) {
          // .tmp 已达/超清单长度：坏残留，删净后整文件重下（不拿它续传）。
          tmp.deleteSync();
          prefixBytes = 0;
        }
        final offset = prefixBytes;
        final requestUrl = url ?? asset.url;
        var response = await dio.get<ResponseBody>(
          requestUrl,
          options: Options(
            responseType: ResponseType.stream,
            // dio 5.11.1 无 Headers.rangeHeader 常量，字面头保跨版本兼容。
            headers: offset > 0 ? {'range': 'bytes=$offset-'} : {},
          ),
          cancelToken: cancelToken,
        );

        var resuming = false;
        if (offset > 0) {
          if (_isTrustworthyRange(response, offset, asset.sizeBytes)) {
            resuming = true;
          } else {
            // 200/坏头一律不信任：删残片、丢弃这一整份响应体，真重发无 Range GET。
            if (tmp.existsSync()) tmp.deleteSync();
            debugPrint('[model-download] 源不支持续传，整文件重下：${asset.fileName}');
            response = await dio.get<ResponseBody>(
              requestUrl,
              options: Options(responseType: ResponseType.stream),
              cancelToken: cancelToken,
            );
          }
        }
        final body = response.data;
        if (body == null) throw StateError('模型下载响应为空：${asset.fileName}');
        final expectedStatus = resuming ? 206 : 200;
        if (response.statusCode != expectedStatus) {
          throw StateError('模型下载失败：${asset.fileName} HTTP ${response.statusCode}');
        }

        final sink = tmp.openWrite(
            mode: resuming ? FileMode.writeOnlyAppend : FileMode.write);
        final capture = _DigestCapture();
        final hash = sha256.startChunkedConversion(capture);
        if (resuming) {
          // 完整文件哈希：先喂已落盘前缀，再喂续传响应体。
          hash.add(await tmp.readAsBytes());
        }
        var received = resuming ? offset : 0;
        try {
          await for (final chunk in body.stream) {
            sink.add(chunk);
            hash.add(chunk);
            received += chunk.length;
            // 上界拦截：清单尺寸是唯一可信长度，错源/被劫持响应不能把
            // 磁盘写满再在末尾才报尺寸不符。
            if (received > asset.sizeBytes) {
              throw StateError(
                  '模型下载超长：${asset.fileName} 已收 $received B > 清单 ${asset.sizeBytes} B');
            }
            _progress.add(ModelDownloadProgress(
              fileName: asset.fileName,
              receivedBytes: received,
              totalBytes: asset.sizeBytes,
            ));
          }
          await sink.close();
        } catch (_) {
          // 取消/断流时 sink 里还有未落盘字节；close 失败不能盖掉原始异常
          // （CancelToken 必须原样抛 DioException.cancel）。取消保留 .tmp。
          try {
            await sink.close();
          } catch (_) {}
          rethrow;
        }
        hash.close();

        final actualSize = await tmp.length();
        if (actualSize != asset.sizeBytes) {
          throw StateError('模型大小不符：${asset.fileName} '
              '实测 $actualSize B，清单 ${asset.sizeBytes} B');
        }
        final actualSha = capture.value!.toString();
        if (actualSha != asset.sha256) {
          throw StateError('模型 sha256 校验失败：${asset.fileName} '
              '实测 $actualSha，清单 ${asset.sha256}');
        }
        await tmp.rename(target.path);
      } catch (e) {
        // 取消/断流保留 .tmp 供续传；所有 StateError（超长/大小/sha/HTTP
        // 状态）都是坏字节，必须删净，绝不拿它们续传。
        if (e is StateError && tmp.existsSync()) tmp.deleteSync();
        rethrow;
      }
    } finally {
      if (sweepOrphans) _busy = false;
    }
  }

  void _beginTask() {
    if (_busy) throw StateError('已有模型下载任务进行中，请等待完成或取消');
    _busy = true;
  }
}
