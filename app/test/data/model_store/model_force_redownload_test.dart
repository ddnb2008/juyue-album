/// MD-df6 强制重下 store 层回归：尺寸匹配的损坏文件恒「已就绪」，长按重下
/// 是唯一自救通道。走 runner 注入口，不碰真网/真目录。
library;

import 'dart:async';
import 'dart:io';

import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_scope_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory base;
  late ModelDownloadStore store;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('force-redownload-test');
  });

  tearDown(() {
    store.dispose();
    if (base.existsSync()) base.deleteSync(recursive: true);
  });

  // 组 B 首件=字典文件（清单最小件之一），预置/断言都只用它。
  ModelAsset asset() => assetsFor(ModelGroup.paddle).first;
  File target() => File('${base.path}/${asset().devicePath}');

  void writeReady(int byte) =>
      target()
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(List<int>.filled(asset().sizeBytes, byte));

  Future<void> waitFinished() async {
    for (var i = 0; i < 1000 && !store.current.finished; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('全链：删旧副本→下载中→重下完成就绪恢复（sha 门后落位）', () async {
    writeReady(0xEE); // 尺寸命中、内容损坏——MD-df6 病灶本体
    final groups = <ModelGroup>[];
    final gate = Completer<void>();
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1024 * 1024 * 1024,
      runnerForTests: (group, token, emit) async {
        runs++;
        groups.add(group);
        emit(ModelDownloadProgress(
          fileName: asset().fileName,
          receivedBytes: 1,
          totalBytes: asset().sizeBytes,
        ));
        await gate.future;
        // 模拟 sha 门后的原子落位：同尺寸新内容。
        target().writeAsBytesSync(List<int>.filled(asset().sizeBytes, 0x5A));
      },
    );
    expect(store.isReady(asset()), isTrue, reason: '尺寸命中即判已就绪（D3）');

    await store.forceRedownload(asset());

    expect(runs, 1, reason: '删件后重走既有下载状态机');
    expect(groups, [asset().group]);
    expect(target().existsSync(), isFalse, reason: '旧本地副本必须先删');
    expect(store.isReady(asset()), isFalse);
    expect(store.current.isDownloading, isTrue, reason: '重下走下载中态');

    gate.complete();
    await waitFinished();

    expect(store.current.finished, isTrue, reason: '重下流程应收尾');
    expect(store.isReady(asset()), isTrue, reason: '新副本落盘后恢复已就绪');
    expect(target().readAsBytesSync(), everyElement(0x5A), reason: '落盘的是新副本');
  });

  test('下载中 forceRedownload 为 no-op：不动磁盘、不重入组任务', () async {
    writeReady(0x11);
    final gate = Completer<void>();
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1024 * 1024 * 1024,
      runnerForTests: (group, token, emit) async {
        runs++;
        await gate.future;
      },
    );
    store.start(asset().group);
    for (var i = 0; i < 100 && !store.current.isDownloading; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(store.current.isDownloading, isTrue);

    await store.forceRedownload(asset());

    expect(target().existsSync(), isTrue, reason: '下载中不得删除本地副本');
    expect(runs, 1, reason: '不得重入第二个组任务');
    gate.complete();
  });

  test('源未配置 forceRedownload 为 no-op：先守卫后删件', () async {
    writeReady(0x22);
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1024 * 1024 * 1024,
      unavailableReasonForTests: (_) => '源未配置（测试）',
      runnerForTests: (group, token, emit) async => runs++,
    );
    expect(store.isReady(asset()), isTrue);

    await store.forceRedownload(asset());

    expect(target().existsSync(), isTrue, reason: '删了却重下不了=数据损失');
    expect(runs, 0);
  });

  test('T6 强制重下：目标与同目录 .tmp 显式删净，续传不得复用坏字节', () async {
    writeReady(0x33);
    final tmp = File('${target().path}.tmp');
    tmp.parent.createSync(recursive: true);
    tmp.writeAsBytesSync(List<int>.filled(11, 0x44));
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1024 * 1024 * 1024,
      runnerForTests: (group, token, emit) async {
        runs++;
        expect(target().existsSync(), isFalse, reason: '旧副本已删');
        expect(tmp.existsSync(), isFalse, reason: '坏 .tmp 必须删净，否则续传复用');
        target().writeAsBytesSync(List<int>.filled(asset().sizeBytes, 0x5A));
      },
    );

    await store.forceRedownload(asset());

    expect(runs, 1);
    expect(target().existsSync(), isTrue, reason: '新副本落位');
    expect(tmp.existsSync(), isFalse);
  });

  test('R-F4a forceRedownload 余量不足：重探后不删目标/.tmp、不启动、中文失败态', () async {
    writeReady(0xEE);
    final tmp = File('${target().path}.tmp');
    tmp.parent.createSync(recursive: true);
    tmp.writeAsBytesSync(List<int>.filled(11, 0x44));
    // 注入值先给充足（缓存），重探时翻成不足——验证 force 重探而不信任旧值。
    var probe = 1024 * 1024 * 1024;
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => probe,
      runnerForTests: (group, token, emit) async => runs++,
    );
    store.tryStart(ModelGroup.paddle); // 缓存充足值，且让失败态先归零
    probe = 1; // 第二次探测=不足
    // 等上一轮 tryStart 的 runner 完成，避免 isDownloading 挡住 force。
    for (var i = 0; i < 100 && !store.current.finished; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    await store.forceRedownload(asset());

    expect(runs, 1, reason: 'force 未启动第二轮下载');
    expect(target().existsSync(), isTrue, reason: '余量不足绝不能删旧副本');
    expect(target().readAsBytesSync(), everyElement(0xEE), reason: '旧内容不变');
    expect(tmp.existsSync(), isTrue, reason: '.tmp 同样保留');
    expect(tmp.readAsBytesSync(), everyElement(0x44));
    expect(store.current.failedMessage, contains('存储空间不足'));
    expect(store.current.failedMessage, contains('MB'));
    expect(store.current.failedFileName, isNotNull);
    expect(store.current.isDownloading, isFalse);
  });

  test('R-F4a forceRedownload 余量未知（-1）：删目标+.tmp 并照常启动', () async {
    writeReady(0x77);
    final tmp = File('${target().path}.tmp');
    tmp.parent.createSync(recursive: true);
    tmp.writeAsBytesSync(List<int>.filled(11, 0x44));
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => -1,
      runnerForTests: (group, token, emit) async {
        runs++;
        expect(target().existsSync(), isFalse);
        expect(tmp.existsSync(), isFalse);
        target().writeAsBytesSync(List<int>.filled(asset().sizeBytes, 0x5A));
      },
    );

    await store.forceRedownload(asset());

    expect(runs, 1, reason: '未知余量按既有语义放行');
    expect(store.current.failedMessage, isNull);
    expect(store.current.isDownloading, isTrue);
    expect(tmp.existsSync(), isFalse);
    expect(target().readAsBytesSync(), everyElement(0x5A));
  });

  test('T6 tryStart：余量不足零请求、中文失败态、runner 不启动', () async {
    var runs = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1,
      runnerForTests: (group, token, emit) async => runs++,
    );

    final message = store.tryStart(ModelGroup.paddle);

    expect(message, isNotNull);
    expect(message, contains('存储空间不足'));
    expect(message, contains('MB'));
    expect(runs, 0, reason: '不足时零网络请求');
    expect(store.current.failedMessage, message);
    expect(store.current.failedFileName, isNotNull);
    expect(store.current.isDownloading, isFalse);
  });

  test('T6 tryStart：余量充足与未知（-1）均放行，返回 null 且 runner 启动', () async {
    for (final available in [1024 * 1024 * 1024, -1]) {
      var runs = 0;
      store = ModelDownloadStore.configure(
        baseDir: base,
        availableBytesForTests: () => available,
        runnerForTests: (group, token, emit) async => runs++,
      );
      expect(store.tryStart(ModelGroup.paddle), isNull,
          reason: 'available=$available 应放行');
      expect(runs, 1);
      expect(store.current.failedMessage, isNull);
      for (var i = 0; i < 100 && !store.current.finished; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(store.current.finished, isTrue);
    }
  });

  test('T6 df -k 解析：Avail 列 KB×1024=字节，失败路径恒 -1', () {
    const sample = 'Filesystem 1K-blocks Used Avail Use% Mounted on\n'
        '/dev/root 1000000 200000 123456 17% /';
    expect(availableBytesFromDf(sample), 123456 * 1024);
    // 列顺序不同仍按表头定位。
    expect(
      availableBytesFromDf('Avail Filesystem\n987 /\n'),
      987 * 1024,
    );
    // 中文 locale df 表头（T6 复审 MINOR：中文设备空间门不得静默失效）。
    expect(
      availableBytesFromDf('文件系统 1K的块 已用 可用 已用% 挂载点\n'
          '/dev/root 1000000 200000 234567 18% /'),
      234567 * 1024,
    );
    for (final bad in [
      '',
      'Filesystem 1K-blocks Used\n/dev/root 1 2 3\n',
      'Filesystem Avail\n/dev/root not-a-number\n',
      'Filesystem Avail\n/dev/root -5\n',
      'Filesystem Avail\n',
    ]) {
      expect(availableBytesFromDf(bad), -1, reason: '不可信输出 $bad');
    }
  });

  test('T6 活跃版本装配：v2 路径命中，成功清理一次旧版，失败零清理', () async {
    final group = ModelGroup.paddle;
    final targetAsset = asset();
    final base2 = await Directory.systemTemp.createTemp('b4-t6-version-ok');
    addTearDown(() {
      if (base2.existsSync()) base2.deleteSync(recursive: true);
    });
    final v2 = Directory('${base2.path}/${group.deviceDir}/v2');
    v2.createSync(recursive: true);
    Directory('${base2.path}/${group.deviceDir}/v3').createSync(recursive: true);
    final old = Directory('${base2.path}/${group.deviceDir}/v0');
    old.createSync(recursive: true);
    File('${old.path}/${targetAsset.fileName}').writeAsBytesSync(const [1]);
    final active = await ModelAssetStore.activeVersionsFromDisk(base2);
    expect(active[group], 3);
    store = ModelDownloadStore.configure(baseDir: base2, activeVersions: active,
        runnerForTests: (g, token, emit) async {
      store.assetStore.fileFor(targetAsset)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(List<int>.filled(targetAsset.sizeBytes, 0x5A));
    });
    expect(store.assetStore.fileFor(targetAsset).path,
        '${base2.path}/${group.deviceDir}/v3/${targetAsset.fileName}');
    store.tryStart(group);
    await waitFinished();
    expect(store.current.finished, isTrue);
    expect(old.existsSync(), isFalse, reason: '成功路径调用 prune 清掉旧版');
    expect(v2.existsSync(), isTrue, reason: '上一版本目录保留');
    expect(Directory('${base2.path}/${group.deviceDir}/v3').existsSync(), isTrue,
        reason: '活跃版本目录保留');

    final baseFail = await Directory.systemTemp.createTemp('b4-t6-version-fail');
    addTearDown(() {
      if (baseFail.existsSync()) baseFail.deleteSync(recursive: true);
    });
    Directory('${baseFail.path}/${group.deviceDir}/v2').createSync(recursive: true);
    Directory('${baseFail.path}/${group.deviceDir}/v3').createSync(recursive: true);
    final keptOld = Directory('${baseFail.path}/${group.deviceDir}/v0');
    keptOld.createSync(recursive: true);
    File('${keptOld.path}/${targetAsset.fileName}').writeAsBytesSync(const [1]);
    store = ModelDownloadStore.configure(baseDir: baseFail,
        activeVersions: {for (final g in ModelGroup.values) g: 3},
        runnerForTests: (g, token, emit) async => throw StateError('模拟失败'));
    store.tryStart(group);
    await waitFinished();
    expect(store.current.finished, isTrue);
    expect(keptOld.existsSync(), isTrue, reason: '失败路径零 prune 调用');
  });
}
