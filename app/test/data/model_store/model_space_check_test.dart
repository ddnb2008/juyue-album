/// T3 下载前磁盘余量预检：纯函数 + 注入余量，零平台通道、零真实网络。
library;

import 'dart:io';

import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_space_check.dart';
import 'package:flutter_test/flutter_test.dart';

ModelAsset syntheticAsset({
  required String fileName,
  required int sizeBytes,
  ModelGroup group = ModelGroup.egg2,
}) =>
    ModelAsset(
      group: group,
      fileName: fileName,
      repositoryPath: fileName,
      url: 'https://example.invalid/$fileName',
      sizeBytes: sizeBytes,
      sha256: '0' * 64,
      source: ModelSource.oss,
    );

void main() {
  const mb = 1024 * 1024;

  test('余量充足返回 ok，message 为空', () {
    final asset = syntheticAsset(fileName: 'a.bin', sizeBytes: 10 * mb);
    final r = checkDownloadSpace(
      availableBytes: 100 * mb,
      pending: [asset],
    );
    expect(r.ok, isTrue);
    expect(r.requiredBytes, 10 * mb + 64 * mb);
    expect(r.message, isNull);
  });

  test('恰好等于需求（含安全余量）为 ok 边界', () {
    final asset = syntheticAsset(fileName: 'a.bin', sizeBytes: 10 * mb);
    final required = 10 * mb + 64 * mb;
    final r = checkDownloadSpace(availableBytes: required, pending: [asset]);
    expect(r.ok, isTrue);
    expect(r.requiredBytes, required);
  });

  test('差 1 字节失败且消息含两个 MB 数字与中文引导', () {
    final asset = syntheticAsset(fileName: 'a.bin', sizeBytes: 10 * mb);
    final required = 74 * mb;
    final r = checkDownloadSpace(availableBytes: required - 1, pending: [asset]);
    expect(r.ok, isFalse);
    expect(r.requiredBytes, required);
    expect(r.availableBytes, required - 1);
    expect(r.message, contains('74.0 MB'));
    expect(r.message, contains('请清理空间或改用云端模式'));
  });

  test('多个 zip 资产时 slack 逐件累加（启发式增量）', () {
    final first = syntheticAsset(fileName: 'a.zip', sizeBytes: 20 * mb);
    final second = syntheticAsset(fileName: 'B.ZIP', sizeBytes: 30 * mb);
    final plain = syntheticAsset(fileName: 'c.bin', sizeBytes: 5 * mb);
    // required = 20+30+5 (待下) + 20*2+30*2 (两份 slack) + 64 (margin) = 219 MB
    final required = 219 * mb;
    final r = checkDownloadSpace(availableBytes: required, pending: [
      first,
      second,
      plain,
    ]);
    expect(r.requiredBytes, required);
    expect(r.ok, isTrue);
    expect(
      checkDownloadSpace(availableBytes: required - 1, pending: [
        first, second, plain,
      ]).ok,
      isFalse,
      reason: 'slack 必须逐件计入需求，而非整组只算一次',
    );
  });

  test('可用量 <=0（未知/耗尽）恒失败', () {
    for (final available in [0, -1]) {
      final r = checkDownloadSpace(
        availableBytes: available,
        pending: [syntheticAsset(fileName: 'a.bin', sizeBytes: 1024)],
      );
      expect(r.ok, isFalse);
      expect(r.availableBytes, available);
      expect(r.message, isNotNull);
    }
  });

  test('pendingAssets 复用 store 尺寸就绪口径过滤已就绪件', () {
    final base = Directory.systemTemp.createTempSync('model-space-check');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final store = ModelAssetStore(base);
    final group = ModelGroup.egg2;
    final assets = assetsFor(group);
    expect(assets.length, greaterThan(2));

    // 稀疏写满第一件：尺寸吻合即 store 判 ready，必须从 pending 中消失。
    final ready = assets.first;
    final f = File('${base.path}/${ready.devicePath}');
    f.createSync(recursive: true);
    final raf = f.openSync(mode: FileMode.write);
    raf.truncateSync(ready.sizeBytes);
    raf.closeSync();
    // 第二件写错尺寸：store 判 missing，须保留在 pending。
    final wrongSize = assets[1];
    final f2 = File('${base.path}/${wrongSize.devicePath}');
    f2.createSync(recursive: true);
    f2.writeAsBytesSync(const [1, 2, 3]);

    expect(store.statusOf(ready).isReady, isTrue);
    final pending = pendingAssets(group, store).toList();
    expect(pending, isNot(contains(same(ready))));
    expect(pending, contains(same(wrongSize)));
    expect(pending.length, assets.length - 1);
    // 未创建的其余件也须在 pending。
    expect(pending, contains(same(assets[2])));
  });
}
