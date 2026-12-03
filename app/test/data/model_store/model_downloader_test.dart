/// 下载核心回归：磁盘态 + .tmp 续传/回退链（本地 HttpServer，零真网）。
///
/// 全程不碰真网：HttpServer 绑 127.0.0.1 随机端口，urlFor 注入本地 URL。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_scope_downloader.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('磁盘态', () {
    test('缺文件/大小不符=未下载，大小命中=已就绪', () async {
      final base = await Directory.systemTemp.createTemp('model-store-test');
      addTearDown(() {
        if (base.existsSync()) base.deleteSync(recursive: true);
      });
      final store = ModelAssetStore(base);
      final asset = egg2Assets.first;
      expect(store.statusOf(asset).isReady, isFalse);
      expect(store.missingNames(ModelGroup.egg2).length, 8);

      Directory('${base.path}/${ModelGroup.egg2.deviceDir}').createSync(recursive: true);
      store.fileFor(asset).writeAsStringSync('stub');
      expect(store.statusOf(asset).isReady, isFalse, reason: '大小不符不算已就绪');

      // 造一个恰好等于清单字节数但内容错误的件：v1 状态判据按大小（D3 取舍）。
      final f = store.fileFor(asset);
      await f.writeAsBytes(List<int>.filled(asset.sizeBytes, 0));
      expect(store.statusOf(asset).isReady, isTrue);
      expect(store.missingNames(ModelGroup.egg2).length, 7);
    });
  });

  group('下载链（本地 HttpServer）', () {
    late Directory base;
    late HttpServer server;
    late StreamSubscription<HttpRequest> sub;
    late List<int> body;
    late List<int> Function() bodyFor;
    late List<Future<void> Function(HttpRequest)> handlers;

    setUp(() async {
      body = utf8.encode('hello-model-bytes');
      bodyFor = () => body;
      handlers = <Future<void> Function(HttpRequest)>[];
      server = await HttpServer.bind('127.0.0.1', 0);
      sub = server.listen((req) async {
        if (handlers.isEmpty) {
          final data = bodyFor();
          req.response.headers.set('Content-Length', data.length);
          req.response.add(data);
        } else {
          final handler = handlers.removeAt(0);
          await handler(req);
        }
        await req.response.close();
      });
      base = await Directory.systemTemp.createTemp('model-download-test');
    });

    tearDown(() async {
      await sub.cancel();
      await server.close(force: true);
      if (base.existsSync()) base.deleteSync(recursive: true);
    });

    /// 合成续传夹具：在目标目录建好并写入合法前缀字节。
    File seedTmp(ModelAsset asset, List<int> prefix) {
      final file = File('${base.path}/${asset.devicePath}.tmp');
      file.parent.createSync(recursive: true);
      return file..writeAsBytesSync(prefix);
    }

    ModelAsset localAsset() => ModelAsset(
          group: ModelGroup.egg2,
          fileName: 'egg_vocab_list.json',
          repositoryPath: 'source.bin',
          url: 'http://127.0.0.1:${server.port}/source.bin',
          sizeBytes: body.length,
          sha256: sha256.convert(body).toString(),
          source: ModelSource.modelScope,
        );

    test('成功：.tmp 落盘 → sha 校验 → 原子 rename（无残留 .tmp）', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      final seen = <ModelDownloadProgress>[];
      final progressSub = downloader.progress.listen(seen.add);
      await downloader.downloadAsset(asset);
      await progressSub.cancel();

      final target = store.fileFor(asset);
      expect(target.existsSync(), isTrue);
      expect(await target.readAsBytes(), body);
      expect(File('${target.path}.tmp').existsSync(), isFalse);
      expect(store.statusOf(asset).isReady, isTrue);
      expect(seen, isNotEmpty);
      expect(seen.last.receivedBytes, body.length);
      expect(seen.last.totalBytes, asset.sizeBytes);
      expect(seen.last.fraction, 1.0);
    });

    test('S23：响应超长即断流（不等收完再比尺寸）', () async {
      // 错源/被劫持响应可以远超清单长度。旧实现只在流结束后比尺寸，
      // 先被灌满 .tmp 才报错；现在收到超过 sizeBytes 的块即抛。
      final asset = localAsset();
      bodyFor = () => List<int>.filled(asset.sizeBytes + 4096, 7);
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      await expectLater(
        downloader.downloadAsset(asset),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('模型下载超长'),
        )),
      );
      expect(store.fileFor(asset).existsSync(), isFalse);
      expect(File('${store.fileFor(asset).path}.tmp').existsSync(), isFalse);
    });

    test('sha 不符：拒收，目标与 .tmp 均不存在', () async {      final asset = localAsset().copyWith(
        sha256: '0000000000000000000000000000000000000000000000000000000000000000',
      );
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      await expectLater(
        downloader.downloadAsset(asset),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('sha256 校验失败'),
        )),
      );
      expect(store.fileFor(asset).existsSync(), isFalse);
      expect(File('${store.fileFor(asset).path}.tmp').existsSync(), isFalse);
      expect(store.statusOf(asset).isReady, isFalse);
    });

    test('清扫：可续传 .tmp 保留，超长/孤儿 .tmp 才删', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      for (final dir in store.groupDirs()) {
        dir.createSync(recursive: true);
      }
      final resumable = seedTmp(asset, body.sublist(0, 5));
      final oversizeName = modelManifest
          .firstWhere((a) => a.fileName == 'egg_vocab_matrix.bin');
      final oversize = File(
        '${base.path}/${oversizeName.group.deviceDir}/${oversizeName.fileName}.tmp',
      );
      oversize.parent.createSync(recursive: true);
      oversize.writeAsBytesSync(List<int>.filled(oversizeName.sizeBytes, 7));
      final orphan = File('${store.groupDirs().last.path}/orphan.tmp')
        ..writeAsStringSync('killed-app-leftover');
      downloader.sweepOrphanTemps();
      expect(resumable.existsSync(), isTrue, reason: '合法前缀可续传，不许无条件删');
      expect(await resumable.readAsBytes(), body.sublist(0, 5));
      expect(oversize.existsSync(), isFalse, reason: '>=清单尺寸的残片必须删');
      expect(orphan.existsSync(), isFalse);
    });

    test('超长 .tmp 预置 → 启动即删净并重下', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, List<int>.filled(asset.sizeBytes + 32, 7));
      final downloader = ModelScopeDownloader(store: store);
      await downloader.downloadAsset(asset);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
    });

    test('组任务严格顺序单文件：并发第二任务直接拒绝', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      final token = CancelToken();
      // 用 sha 不符的件让首个任务很快抛错，但占用窗口内仍能验互斥。
      final bad = asset.copyWith(sha256: '0' * 64);
      final first = downloader.downloadGroup(ModelGroup.egg2,
          cancelToken: token, urlFor: (a) => asset.url);
      // downloadGroup 在首个 await 前已同步置 busy，紧接着即可验互斥。
      expect(downloader.isBusy, isTrue);
      await expectLater(
        downloader.downloadAsset(bad),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('已有模型下载任务'),
        )),
      );
      // 组任务实际会因大小/sha 不符拒收（11 件共用同一测试体），吞掉结果。
      await expectLater(first, throwsA(anything));
    });

    test('206 续传：Range 头正确 + 哈希覆盖前缀 + 进度从断点起', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 10));
      final seenHeaders = <String?>[];
      final seenPaths = <String>[];
      handlers.add((req) async {
        seenPaths.add(req.uri.path);
        seenHeaders.add(req.headers.value('range'));
        final start = 10;
        final data = body.sublist(start);
        req.response.statusCode = 206;
        req.response.headers.set('Content-Range', 'bytes $start-${body.length - 1}/${body.length}');
        req.response.headers.set('Content-Length', data.length);
        req.response.add(data);
      });
      final downloader = ModelScopeDownloader(store: store);
      final progress = <ModelDownloadProgress>[];
      final progressSub = downloader.progress.listen(progress.add);
      await downloader.downloadAsset(asset, sweepOrphans: false);
      await progressSub.cancel();
      expect(seenHeaders, ['bytes=10-']);
      expect(seenPaths, ['/source.bin']);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
      expect(progress.first.receivedBytes, 17,
          reason: '续传进度为累计字节（前缀+本轮首块）');
      expect(progress.every((p) => p.fraction <= 1.0), isTrue);
      expect(store.fileFor(asset).readAsBytesSync().length, body.length,
          reason: '最终文件含前缀+响应体共 17B');
      expect(progress.last.fraction, 1.0);
    });

    test('200 不支持续传：删 .tmp 后真重发无 Range GET 并全量重写', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 10));
      final requests = <String?>[];
      final logs = <String>[];
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.statusCode = 200;
        req.response.headers.set('Content-Length', body.length);
        req.response.add(body);
      });
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.headers.set('Content-Length', body.length);
        req.response.add(body);
      });
      final original = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      try {
        final downloader = ModelScopeDownloader(store: store);
        await downloader.downloadAsset(asset, sweepOrphans: false);
      } finally {
        debugPrint = original;
      }
      expect(requests, ['bytes=10-', null], reason: '200 后必须真重发无 Range GET');
      expect(logs.any((l) => l.contains('源不支持续传，整文件重下')), isTrue);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
    });

    test('Content-Range total 不符：视为不可信并显式重下', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 10));
      final requests = <String?>[];
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.statusCode = 206;
        req.response.headers.set('Content-Range', 'bytes 10-${body.length - 1}/999');
        req.response.headers.set('Content-Length', body.length - 10);
        req.response.add(body.sublist(10));
      });
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.headers.set('Content-Length', body.length);
        req.response.add(body);
      });
      final downloader = ModelScopeDownloader(store: store);
      await downloader.downloadAsset(asset, sweepOrphans: false);
      expect(requests, ['bytes=10-', null]);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
    });

    test('sha 失败：即使有前缀也不拿坏字节续传，.tmp 删除', () async {
      final asset = localAsset().copyWith(
        sha256: '0' * 64,
      );
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 8));
      final downloader = ModelScopeDownloader(store: store);
      await expectLater(
        downloader.downloadAsset(asset, sweepOrphans: false),
        throwsA(isA<StateError>().having(
          (e) => e.message, 'message', contains('sha256 校验失败'))),
      );
      expect(tmp.existsSync(), isFalse);
      expect(store.fileFor(asset).existsSync(), isFalse);
    });


    test('206 但缺 Content-Range：视为不可信并显式重下', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 10));
      final requests = <String?>[];
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.statusCode = 206;
        req.response.headers.set('Content-Length', body.length - 10);
        req.response.add(body.sublist(10));
      });
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.headers.set('Content-Length', body.length);
        req.response.add(body);
      });
      final downloader = ModelScopeDownloader(store: store);
      await downloader.downloadAsset(asset, sweepOrphans: false);
      expect(requests, ['bytes=10-', null]);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
    });

    test('取消：DioException.cancel 原样抛出且 .tmp 保留供续传', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final downloader = ModelScopeDownloader(store: store);
      final token = CancelToken();
      // 合成慢响应：声明完整 Content-Length 但只发首块，挂住连接直到取消。
      final slowServer = await HttpServer.bind('127.0.0.1', 0);
      final slowSub = slowServer.listen((req) async {
        req.response.headers.set('Content-Length', body.length);
        req.response.add(body.sublist(0, 4));
      });
      addTearDown(() async {
        await slowSub.cancel();
        await slowServer.close(force: true);
      });
      final slowAsset = asset.copyWith(
        url: 'http://127.0.0.1:${slowServer.port}/source.bin',
      );
      final future = downloader.downloadAsset(slowAsset, cancelToken: token);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      token.cancel();
      await expectLater(
        future,
        throwsA(isA<DioException>().having(
          (e) => e.type, 'type', DioExceptionType.cancel)),
      );
      // 取消不得删 .tmp；若首块已刷盘，字节必须与合成体前缀逐位一致。
      final tmp = File('${store.fileFor(slowAsset).path}.tmp');
      expect(tmp.existsSync(), isTrue);
      final kept = await tmp.readAsBytes();
      expect(kept, body.sublist(0, kept.length));
      expect(store.fileFor(slowAsset).existsSync(), isFalse);
    });

    test('取消保留的 .tmp 可从断点续传完成', () async {
      final asset = localAsset();
      final store = ModelAssetStore(base);
      final tmp = seedTmp(asset, body.sublist(0, 10));
      final requests = <String?>[];
      handlers.add((req) async {
        requests.add(req.headers.value('range'));
        req.response.statusCode = 206;
        req.response.headers.set('Content-Range', 'bytes 10-${body.length - 1}/${body.length}');
        req.response.headers.set('Content-Length', body.length - 10);
        req.response.add(body.sublist(10));
      });
      final downloader = ModelScopeDownloader(store: store);
      await downloader.downloadAsset(asset, sweepOrphans: false);
      expect(requests, ['bytes=10-']);
      expect(await store.fileFor(asset).readAsBytes(), body);
      expect(tmp.existsSync(), isFalse);
    });
  });
}

extension on ModelAsset {
  ModelAsset copyWith({String? sha256, String? url, int? sizeBytes}) {
    final a = this;
    return ModelAsset(
      group: a.group,
      fileName: a.fileName,
      repositoryPath: a.repositoryPath,
      url: url ?? a.url,
      sizeBytes: sizeBytes ?? a.sizeBytes,
      sha256: sha256 ?? a.sha256,
      source: a.source,
    );
  }
}
