/// R-F2 分组活跃版本回归（合成目录 + 本地 HttpServer，零真网/零用户内容）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_scope_downloader.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<Directory> fresh(String prefix) async {
    final dir = await Directory.systemTemp.createTemp(prefix);
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }

  /// 稀疏写入清单尺寸的就绪件（v1 判据=存在+大小，零真实模型字节）。
  void seedReady(ModelAssetStore store, ModelAsset asset) {
    final f = store.fileFor(asset)
      ..parent.createSync(recursive: true);
    final raf = f.openSync(mode: FileMode.write);
    raf.truncateSync(asset.sizeBytes);
    raf.closeSync();
  }

  test('v1 根路径字节兼容：零 vN 目录时逐件解析路径等于旧 devicePath', () async {
    final base = await fresh('f2-v1-compat');
    expect(installedVersions(ModelGroup.egg2, base), isEmpty);
    expect(installedVersions(ModelGroup.paddle, base), isEmpty);
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    for (final group in ModelGroup.values) {
      expect(versions[group], 1, reason: group.name);
    }
    final store = ModelAssetStore(base, activeVersions: versions);
    for (final asset in modelManifest) {
      expect(store.fileFor(asset).path, '${base.path}/${asset.devicePath}',
          reason: asset.fileName);
      expect(store.versionFor(asset.group), 1);
    }
    expect(store.groupDirs().map((d) => d.path), [
      '${base.path}/${ModelGroup.egg2.deviceDir}',
      '${base.path}/${ModelGroup.paddle.deviceDir}',
    ]);
  });

  test('仅 paddle v2：paddle 走 v2、egg2 八件保留 v1 根路径且就绪态绿', () async {
    final base = await fresh('f2-paddle-only');
    Directory('${base.path}/${ModelGroup.paddle.deviceDir}/v2').createSync(recursive: true);
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    expect(versions[ModelGroup.paddle], 2);
    expect(versions[ModelGroup.egg2], 1);
    final store = ModelAssetStore(base, activeVersions: versions);
    for (final asset in egg2Assets) {
      seedReady(store, asset);
      expect(store.fileFor(asset).path, '${base.path}/${asset.devicePath}',
          reason: asset.fileName);
      expect(store.statusOf(asset).isReady, isTrue, reason: asset.fileName);
    }
    expect(store.missingNames(ModelGroup.egg2), isEmpty);
    for (final asset in paddleAssets) {
      expect(store.fileFor(asset).path,
          '${base.path}/${asset.group.deviceDir}/v2/${asset.fileName}',
          reason: asset.fileName);
    }
    // 按组独立 prune：egg2 v1 零操作；paddle 的旧版才参与清理。
    expect(store.pruneOldVersions(ModelGroup.egg2), isEmpty);
  });

  test('仅 egg2 v2：egg2 走 v2、paddle 三件保留 v1 根路径且就绪态绿', () async {
    final base = await fresh('f2-egg-only');
    Directory('${base.path}/${ModelGroup.egg2.deviceDir}/v2').createSync(recursive: true);
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    expect(versions[ModelGroup.egg2], 2);
    expect(versions[ModelGroup.paddle], 1);
    final store = ModelAssetStore(base, activeVersions: versions);
    for (final asset in paddleAssets) {
      seedReady(store, asset);
      expect(store.fileFor(asset).path, '${base.path}/${asset.devicePath}',
          reason: asset.fileName);
      expect(store.statusOf(asset).isReady, isTrue, reason: asset.fileName);
    }
    expect(store.missingNames(ModelGroup.paddle), isEmpty);
    expect(store.fileFor(egg2Assets.first).path,
        '${base.path}/${ModelGroup.egg2.deviceDir}/v2/${egg2Assets.first.fileName}');
  });

  test('prune 逐组隔离：paddle v2 存在时 egg2 v0/v1 不被跨组 max 误删', () async {
    final base = await fresh('f2-prune-group-isolation');
    Directory('${base.path}/${ModelGroup.paddle.deviceDir}/v2').createSync(recursive: true);
    final eggDir = '${base.path}/${ModelGroup.egg2.deviceDir}';
    final eggV0 = Directory('$eggDir/v0');
    final eggV1 = Directory('$eggDir/v1');
    for (final d in [eggV0, eggV1]) {
      d.createSync(recursive: true);
      // 只用清单已知文件名，确保若发生跨组回归时清理不会被未知文件守卫挡住。
      for (final a in egg2Assets) {
        File('${d.path}/${a.fileName}').writeAsBytesSync(Uint8List(1));
      }
    }
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    expect(versions[ModelGroup.egg2], 1);
    expect(versions[ModelGroup.paddle], 2);
    final store = ModelAssetStore(base, activeVersions: versions);
    expect(store.pruneOldVersions(ModelGroup.egg2), isEmpty);
    expect(eggV0.existsSync(), isTrue, reason: 'egg2 活跃 v1，跨组 v2 不得触发本组清理');
    expect(eggV1.existsSync(), isTrue, reason: 'egg2 活跃 v1，物理 v1 演练目录须保留');
  });

  test('v2 目标目录由 store 解析点预建：本地 HttpServer 落位与 .tmp 清扫分组隔离', () async {
    final base = await fresh('f2-download-dirs');
    Directory('${base.path}/${ModelGroup.paddle.deviceDir}/v2').createSync(recursive: true);
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    final store = ModelAssetStore(base, activeVersions: versions);
    final body = utf8.encode('f2-synthetic');
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
    });
    server.listen((req) async {
      req.response.headers.set('Content-Length', body.length);
      req.response.add(body);
      await req.response.close();
    });
    final asset = ModelAsset(
      group: ModelGroup.paddle,
      fileName: 'f2_synthetic.bin',
      repositoryPath: 'f2_synthetic.bin',
      url: 'http://127.0.0.1:${server.port}/f2_synthetic.bin',
      sizeBytes: body.length,
      sha256: sha256.convert(body).toString(),
      source: ModelSource.oss,
    );
    final downloader = ModelScopeDownloader(store: store, dio: Dio());
    await downloader.downloadAsset(asset);
    final target = store.fileFor(asset);
    expect(target.parent.path, '${base.path}/${ModelGroup.paddle.deviceDir}/v2');
    expect(await target.readAsBytes(), body);
    // sweep 同时覆盖各组活跃目录：v2 目标目录的孤儿 .tmp 也须被清掉。
    final orphan = File('${target.parent.path}/f2_orphan.tmp')
      ..writeAsStringSync('leftover');
    downloader.sweepOrphanTemps();
    expect(orphan.existsSync(), isFalse);
  });
}
