import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/data/model_store/model_integrity.dart';
// 波 1 T4 端到端用例新增依赖（原导入块逐字保留在上）。
import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_scope_downloader.dart';

void main() {
  setUp(() {
    ModelIntegrity.resetMemo();
  });

  late Directory tmp;
  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('model_integrity_test');
  });
  tearDownAll(() {
    tmp.deleteSync(recursive: true);
  });

  File writeBytes(String name, Uint8List bytes) {
    final f = File('${tmp.path}/$name');
    f.writeAsBytesSync(bytes);
    return f;
  }

  test('correct file verifies true', () async {
    final bytes = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    final f = writeBytes('good.bin', bytes);
    final sha = sha256.convert(bytes).toString();
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);
  });

  test('same-size corruption verifies false (core case: flipped byte, identical size)', () async {
    final bytes = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    final f = writeBytes('corrupt.bin', bytes);
    final sha = sha256.convert(bytes).toString();
    // 同尺寸翻转一字节：下载闸的 lengthSync 比对拦不住的正是这类。
    bytes[513] = (bytes[513] + 1) % 251;
    writeBytes('corrupt.bin', bytes);
    expect(await ModelIntegrity.verifyFile(f, sha), isFalse);
  });

  test('memoization: second verify of unchanged file does not re-hash', () async {
    // 锁「绝不 per-frame 哈希」契约：首次真算（8MB），二次命中记忆化必须远快于重算。
    final rnd = Random(7);
    final bytes = Uint8List.fromList(
        List.generate(8 * 1024 * 1024, (_) => rnd.nextInt(256)));
    final f = writeBytes('big.bin', bytes);
    final sha = sha256.convert(bytes).toString();

    final t0 = DateTime.now();
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);
    final first = DateTime.now().difference(t0);

    final t1 = DateTime.now();
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);
    final second = DateTime.now().difference(t1);

    // 阈值放宽到 <50ms 防抖；真重算 8MB 应在 ~150ms 量级。
    expect(second.inMilliseconds, lessThan(50),
        reason: 'second=$second first=$first (memo hit must skip hashing)');
  });

  test('size/mtime change busts the memo', () async {
    final bytes = Uint8List.fromList(List.filled(512, 1));
    final f = writeBytes('bust.bin', bytes);
    final sha = sha256.convert(bytes).toString();
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);

    // 同尺寸换内容 + 强制新 mtime：记忆化键 (路径,size,mtime) 失效，须重算判 false。
    final tampered = Uint8List.fromList(List.filled(512, 2));
    f.writeAsBytesSync(tampered);
    f.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 1)));
    expect(await ModelIntegrity.verifyFile(f, sha), isFalse);
  });

  test('missing file verifies false', () async {
    expect(
        await ModelIntegrity.verifyFile(File('${tmp.path}/nope.bin'),
            '0' * 64),
        isFalse);
  });

  // 波 1 T4：memo 键必须含期望 sha（A1）。同一文件、同一 size/mtime，
  // 换一个期望摘要不能回放上一次的 true；否则 shaOverride 测试缝与清单
  // 修订场景会把同尺寸损坏件放进 ORT。
  test('memo 键含 expectedSha256：同一文件换期望值须重新对账', () async {
    final bytes = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    final f = writeBytes('memo-key.bin', bytes);
    final sha = sha256.convert(bytes).toString();
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);
    expect(await ModelIntegrity.verifyFile(f, sha.toUpperCase()), isTrue,
        reason: '大小写归一后仍是同一期望值，应命中记忆化');
    expect(await ModelIntegrity.verifyFile(f, '0' * 64), isFalse);
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue,
        reason: '失败不得污染正向记忆化，正确摘要仍放行');
    // 反向：先缓存 true，再换期望值仍须重新对账（键里带期望摘要，
    // 否则缓存 true 会被回放给一个不同判据）。
    final g = writeBytes('memo-key-reverse.bin', bytes);
    expect(await ModelIntegrity.verifyFile(g, '0' * 64), isFalse);
    expect(await ModelIntegrity.verifyFile(g, sha), isTrue);
    expect(await ModelIntegrity.verifyFile(g, '1' * 64), isFalse);
    expect(await ModelIntegrity.verifyFile(g, sha), isTrue);
  });

  // 波 1 T4：verifyFile 只缓存成功结果（负缓存跨删除回放会把重下后的
  // 正确件再次判死并删除，自愈退化成删除循环）。
  test('失败不缓存：同 path/size/mtime 换成正确内容后重新校验放行', () async {
    final good = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    final sha = sha256.convert(good).toString();
    final f = writeBytes('negative-memo.bin', Uint8List(1024));
    final mtime = DateTime.fromMillisecondsSinceEpoch(1700000000123);
    f.setLastModifiedSync(mtime);
    expect(await ModelIntegrity.verifyFile(f, sha), isFalse);

    // 写完再钉回同一 mtime：模拟 rename 保留 .tmp 时间戳 / 解包保留归档
    // 时间戳。键逐位相同，若缓存了 false 就会在这里误判。
    f.writeAsBytesSync(good);
    f.setLastModifiedSync(mtime);
    expect(f.statSync().modified.millisecondsSinceEpoch,
        mtime.millisecondsSinceEpoch);
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue);
    expect(await ModelIntegrity.verifyFile(f, sha), isTrue,
        reason: '第二次应命中正向记忆化');
  });

  // 变异锁：把「只缓存成功」改回缓存全部结果时，第二次对同一坏件的调用
  // 必须重新哈希而不是回放第一次的 false/Dart 真值误用；这里直接对
  // verifyAsset 的拒收链加重放，锁住自愈闭环不退化成隔离循环。
  test('坏件连续两次消费均拒收并隔离：失败结果不进正向记忆化', () async {
    final base = await Directory.systemTemp.createTemp('w1t4-negative-memo-2');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final good = Uint8List.fromList(List.generate(2048, (i) => (i * 13 + 9) & 0xFF));
    // 此处自定义小件与合成 sha 仅作函数级 seam，不代表生产清单字节数
    // （生产字典件 74947B）；该文件名在生产确由 verifyAsset 消费。
    final asset = ModelAsset(
      group: ModelGroup.paddle,
      fileName: 'ppocr_keys_v6_small_utf8.txt',
      repositoryPath: 'replay.bin',
      url: 'http://127.0.0.1:0/replay.bin',
      sizeBytes: good.length,
      sha256: sha256.convert(good).toString(),
      source: ModelSource.modelScope,
    );
    Directory('${base.path}/${asset.group.deviceDir}').createSync(recursive: true);
    final f = File('${base.path}/${asset.devicePath}');
    final mtime = DateTime.fromMillisecondsSinceEpoch(1700000000456);
    final bad = Uint8List.fromList(List.filled(good.length, 6));

    for (var round = 1; round <= 2; round++) {
      f.writeAsBytesSync(bad);
      f.setLastModifiedSync(mtime);
      await expectLater(ModelIntegrity.verifyAsset(f, asset),
          throwsA(isA<StateError>().having(
              (e) => e.message, 'message', contains('内容与清单不一致'))),
          reason: '第 $round 轮坏件必须被拒；失败结果不得缓存成放行');
      expect(f.existsSync(), isFalse,
          reason: '第 $round 轮坏件必须隔离（rename 为 .bad），否则下载器按尺寸永远判 ready');
      expect(File('${f.path}.bad').existsSync(), isTrue,
          reason: '第 $round 轮坏件必须被隔离为 .bad 文件');
      // 清理 .bad 文件以便下一轮
      File('${f.path}.bad').deleteSync();
    }
  });

  // 波 1 T4（#3 / A2）：真正走 verifyAsset 消费闸的件（paddle 字典件）
  // 同尺寸损坏 → 隔离为 .bad → statusOf missing → 下载器重下 → 再次消费放行。
  // 用本地 HttpServer，不碰真网；mtime 钉死覆盖负缓存跨删除回放。
  test('同尺寸损坏件自愈全链：verifyAsset 隔离 .bad → statusOf missing → '
      '下载器重下 → 再次 verifyAsset 放行', () async {
    final base = await Directory.systemTemp.createTemp('w1t4-selfheal');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final good = Uint8List.fromList(List.generate(4096, (i) => (i * 31 + 7) & 0xFF));
    // 此处自定义小件与合成 sha 仅作函数级 seam，不代表生产清单字节数
    // （生产字典件 74947B）；该文件名在生产确由 verifyAsset 消费。
    final asset = ModelAsset(
      group: ModelGroup.paddle,
      fileName: 'ppocr_keys_v6_small_utf8.txt',
      repositoryPath: 'source.bin',
      url: 'http://127.0.0.1:0/source.bin',
      sizeBytes: good.length,
      sha256: sha256.convert(good).toString(),
      source: ModelSource.modelScope,
    );
    final store = ModelAssetStore(base);
    final dir = Directory('${base.path}/${asset.group.deviceDir}');
    dir.createSync(recursive: true);
    final target = store.fileFor(asset);
    final mtime = DateTime.fromMillisecondsSinceEpoch(1700000000123);

    // 同尺寸错误内容（与正确件等长），钉固定 mtime。
    target.writeAsBytesSync(Uint8List.fromList(List.filled(good.length, 3)));
    target.setLastModifiedSync(mtime);
    expect(store.statusOf(asset).isReady, isTrue,
        reason: '前态复现：尺寸命中即误判 ready');

    await expectLater(
      ModelIntegrity.verifyAsset(target, asset),
      throwsA(isA<StateError>().having(
          (e) => e.message, 'message', contains('内容与清单不一致'))),
    );
    expect(target.existsSync(), isFalse, reason: '坏件必须隔离');
    expect(File('${target.path}.bad').existsSync(), isTrue, reason: '坏件必须被隔离为 .bad');
    expect(store.statusOf(asset).isReady, isFalse);
    expect(store.missingNames(ModelGroup.paddle), contains(asset.fileName));

    final server = await HttpServer.bind('127.0.0.1', 0);
    final sub = server.listen((req) async {
      req.response.headers.set('Content-Length', good.length);
      req.response.add(good);
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await server.close(force: true);
    });
    final downloader = ModelScopeDownloader(store: store);
    // downloadGroup 按清单整组遍历，测试小件与清单同名但尺寸不同；这里直接
    // 调单件入口（组任务内部对每件调用的就是它，且同样先查 statusOf）。
    expect(store.statusOf(asset).isReady, isFalse,
        reason: '重试入口的前置条件：坏件已被删成 missing');
    await downloader.downloadAsset(asset,
        url: 'http://127.0.0.1:${server.port}/source.bin');

    expect(target.existsSync(), isTrue, reason: '重试必须真的重下');
    expect(await target.readAsBytes(), good);
    expect(store.statusOf(asset).isReady, isTrue);

    // 覆盖 BLOCKER：正确件以相同 size/mtime 放回同一路径时，负缓存不得
    // 把再次消费判死并删件（自愈闭环不能退化成删除循环）。
    target.setLastModifiedSync(mtime);
    expect(target.statSync().modified.millisecondsSinceEpoch,
        mtime.millisecondsSinceEpoch);
    expect(await ModelIntegrity.verifyAsset(target, asset), isTrue);
    expect(target.existsSync(), isTrue, reason: '正确件不得被负缓存误删');
    expect(await ModelIntegrity.verifyAsset(target, asset), isTrue);
    expect(target.existsSync(), isTrue);
  });

  // 组级重试入口：坏件被删后 downloadGroup 必须真的发起下载，而不是按
  // 尺寸判 ready 跳过（#3 原始 BLOCKER 的失败形态）。清单 sha 是真实模型
  // 摘要，测试树里没有真件，故此处故意喂合成字节——能走到 sha 校验失败
  // 恰是「没有跳过」的铁证；成功重命名链由上一条 downloadAsset 用例锁定。
  test('downloadGroup 不再跳过同尺寸损坏件：删件后真的发起重下', () async {
    final base = await Directory.systemTemp.createTemp('w1t4-group-retry');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final store = ModelAssetStore(base);
    final dir = Directory('${base.path}/${ModelGroup.paddle.deviceDir}');
    dir.createSync(recursive: true);
    final dict = paddleAssets
        .firstWhere((a) => a.fileName == 'ppocr_keys_v6_small_utf8.txt');

    // 另外两件按清单尺寸稀疏写满 → 组任务按 statusOf 跳过，不触网。
    for (final a in paddleAssets.where((a) => a != dict)) {
      final raf = store.fileFor(a).openSync(mode: FileMode.write);
      raf.truncateSync(a.sizeBytes);
      raf.closeSync();
      expect(store.statusOf(a).isReady, isTrue);
    }
    // 字典件同尺寸损坏 → 消费闸拒收并删件。
    final target = store.fileFor(dict);
    target.writeAsBytesSync(Uint8List(dict.sizeBytes));
    expect(store.statusOf(dict).isReady, isTrue);
    await expectLater(ModelIntegrity.verifyAsset(target, dict),
        throwsA(isA<StateError>()));
    expect(target.existsSync(), isFalse);
    expect(store.missingNames(ModelGroup.paddle), [dict.fileName]);

    final body = Uint8List.fromList(
        List.generate(dict.sizeBytes, (i) => (i * 17 + 5) & 0xFF));
    final server = await HttpServer.bind('127.0.0.1', 0);
    final sub = server.listen((req) async {
      req.response.headers.set('Content-Length', body.length);
      req.response.add(body);
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await server.close(force: true);
    });

    await expectLater(
      ModelScopeDownloader(store: store).downloadGroup(
        ModelGroup.paddle,
        urlFor: (a) => 'http://127.0.0.1:${server.port}/source.bin',
      ),
      throwsA(isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(contains(dict.fileName), contains('sha256 校验失败')),
      )),
      // HEAD 基线（不删件）会静默跳过、正常返回，此断言即为 RED。
    );
    expect(File('${target.path}.tmp').existsSync(), isFalse);
    expect(target.existsSync(), isFalse);
  });

  // 上条的对照：损坏件被拒删除后，同 path/size/mtime 写回正确件并直接
  // 调消费闸（不经下载器），专门锁「verifyAsset 删除后不失效 memo」这一环。
  test('坏件删除后同键放回正确件：verifyAsset 不回放负缓存', () async {
    final base = await Directory.systemTemp.createTemp('w1t4-no-negative-replay');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final good = Uint8List.fromList(List.generate(1024, (i) => i % 251));
    // 此处自定义小件与合成 sha 仅作函数级 seam，不代表生产清单字节数
    // （生产字典件 74947B）；该文件名在生产确由 verifyAsset 消费。
    final asset = ModelAsset(
      group: ModelGroup.paddle,
      fileName: 'ppocr_keys_v6_small_utf8.txt',
      repositoryPath: 'local.bin',
      url: 'http://127.0.0.1:0/local.bin',
      sizeBytes: good.length,
      sha256: sha256.convert(good).toString(),
      source: ModelSource.modelScope,
    );
    Directory('${base.path}/${asset.group.deviceDir}').createSync(recursive: true);
    final f = File('${base.path}/${asset.devicePath}');
    final mtime = DateTime.fromMillisecondsSinceEpoch(1700000000123);
    f.writeAsBytesSync(Uint8List(good.length));
    f.setLastModifiedSync(mtime);
    await expectLater(ModelIntegrity.verifyAsset(f, asset),
        throwsA(isA<StateError>()));
    expect(f.existsSync(), isFalse);

    f.writeAsBytesSync(good);
    f.setLastModifiedSync(mtime);
    expect(await ModelIntegrity.verifyAsset(f, asset), isTrue);
    expect(f.existsSync(), isTrue);
  });

  // T4：版本路径解析 / 盘上活跃版本 / 旧版保留恰好一份（仅合成目录与文件）。
  test('T4 版本路径与活跃版本解析：v1 兼容旧路径、v2 版本目录、盘上 v2→active=2', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-version-paths');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final asset = paddleAssets.first;
    final v1Store = ModelAssetStore(base);
    expect(v1Store.fileForVersion(asset, 1).path, v1Store.fileFor(asset).path);
    expect(v1Store.fileForVersion(asset, 1).path,
        '${base.path}/${asset.devicePath}');
    final v2Store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 2});
    expect(v2Store.fileFor(asset).path,
        '${base.path}/${asset.group.deviceDir}/v2/${asset.fileName}');
    expect(v2Store.fileFor(asset).path, contains('/v2/'));
    expect(v2Store.fileFor(asset).path.endsWith('/${asset.fileName}'), isTrue);

    // 空目录=1；同路径文件占位等同无目录（existsSync=false，不触发 catch）。
    expect((await ModelAssetStore.activeVersionsFromDisk(base))[ModelGroup.paddle], 1);
    final filePlaceholder = File('${base.path}/${ModelGroup.paddle.deviceDir}');
    filePlaceholder.writeAsStringSync('not a dir');
    expect((await ModelAssetStore.activeVersionsFromDisk(base))[ModelGroup.paddle], 1);
    filePlaceholder.deleteSync();

    // 合成 v2 目录（绝不造 v1/ 子目录）。
    Directory('${base.path}/${asset.group.deviceDir}/v2').createSync(recursive: true);
    expect((await ModelAssetStore.activeVersionsFromDisk(base))[ModelGroup.paddle], 2);
  });

  test('T4 activeVersionsFromDisk：真实抛错时走 catch 回落全组 v1', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-active-throw');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    // 真 Directory 在 zone 外构造；override 回退只返回现成对象，零工厂重入。
    final paddleDir = Directory('${base.path}/${ModelGroup.paddle.deviceDir}');
    final egg2Dir = Directory('${base.path}/${ModelGroup.egg2.deviceDir}');
    final rawDirs = <String, Directory>{
      paddleDir.path: paddleDir,
      egg2Dir.path: egg2Dir,
    };
    final throwingChild = _ExistsThrowingDirectory(paddleDir.path);
    Directory createDirectory(String path) => path == throwingChild.path
        ? throwingChild
        : rawDirs[path] ?? Directory.systemTemp;
    // 先证伪异常来源：绕过 catch 的纯函数确实抛 FileSystemException，
    // 证明测试不是 StackOverflow 假象。
    await expectLater(
      () async => IOOverrides.runZoned(
        () async => activeVersionsFromInstalledDirs(base),
        createDirectory: createDirectory,
      ),
      throwsA(isA<FileSystemException>()),
    );
    // 生产 catch 必须吞掉同一异常并回落 1。
    final fallback = await IOOverrides.runZoned(
      () => ModelAssetStore.activeVersionsFromDisk(base),
      createDirectory: createDirectory,
    );
    for (final group in ModelGroup.values) {
      expect(fallback[group], 1, reason: group.name);
    }
  });

  test('T4 pruneOldVersions：active=3 留 v2 删 v0，返回 [0]', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-prune');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final group = ModelGroup.paddle;
    for (final v in [0, 2, 3]) {
      final d = Directory('${base.path}/${group.deviceDir}/v$v');
      d.createSync(recursive: true);
      for (final a in assetsFor(group)) {
        File('${d.path}/${a.fileName}').writeAsBytesSync(Uint8List(1));
      }
    }
    final store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 3});
    expect(store.pruneOldVersions(group), [0]);
    expect(Directory('${base.path}/${group.deviceDir}/v0').existsSync(), isFalse);
    expect(Directory('${base.path}/${group.deviceDir}/v2').existsSync(), isTrue);
    expect(Directory('${base.path}/${group.deviceDir}/v3').existsSync(), isTrue);
    // 幂等：再调用零操作。
    expect(store.pruneOldVersions(group), isEmpty);
  });

  test('T4 pruneOldVersions：listSync 抛 FileSystemException 跳过而不扩散', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-prune-list-throw');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final group = ModelGroup.paddle;
    // 真盘上造 v0/v1/v2/v3 让 v0/v1 成为待清理目标；伪造 v0 的 listSync 真抛，
    // 生产必须先发现待清理版本，再进入被扩包的清理段。
    for (final v in [0, 1, 2, 3]) {
      Directory('${base.path}/${group.deviceDir}/v$v').createSync(recursive: true);
    }
    final badV0 = _ListThrowingDirectory('${base.path}/${group.deviceDir}/v0');
    final groupDir = Directory('${base.path}/${group.deviceDir}');
    final egg2Dir = Directory('${base.path}/${ModelGroup.egg2.deviceDir}');
    final rawDirs = <String, Directory>{
      groupDir.path: groupDir,
      egg2Dir.path: egg2Dir,
    };
    await IOOverrides.runZoned(
      () async {
        // 先证伪异常来源：裸 listSync 真抛 FileSystemException。
        expect(
          () => badV0.listSync(followLinks: false),
          throwsA(isA<FileSystemException>()),
        );
        final store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 2});
        expect(store.pruneOldVersions(group), isEmpty);
      },
      createDirectory: (path) =>
          path == badV0.path ? badV0 : rawDirs[path] ?? Directory.systemTemp,
    );
  });

  test('T4 pruneOldVersions：目录含未知文件整体跳过并保留', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-unknown');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final group = ModelGroup.paddle;
    final old = Directory('${base.path}/${group.deviceDir}/v0');
    old.createSync(recursive: true);
    final known = assetsFor(group).first;
    File('${old.path}/${known.fileName}').writeAsBytesSync(Uint8List(1));
    File('${old.path}/my-notes.txt').writeAsStringSync('user file');
    // F-T4-MAJOR：任意后缀的未知文件（含用户自建 .tmp/.bad）必须整目录跳过。
    File('${old.path}/my-private-notes.tmp').writeAsStringSync('user temp');
    File('${old.path}/my-private-notes.bad').writeAsStringSync('user backup');
    final newer = Directory('${base.path}/${group.deviceDir}/v2');
    newer.createSync(recursive: true);
    final store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 3});
    expect(store.pruneOldVersions(group), isEmpty);
    expect(old.existsSync(), isTrue);
    expect(File('${old.path}/my-notes.txt').existsSync(), isTrue);
    expect(File('${old.path}/my-private-notes.tmp').existsSync(), isTrue);
    expect(File('${old.path}/my-private-notes.bad').existsSync(), isTrue);
    // 非 File 实体（子目录）同样跳过。
    Directory('${old.path}/subdir').createSync();
    expect(store.pruneOldVersions(group), isEmpty);
    expect(old.existsSync(), isTrue);
  });

  test('T4 pruneOldVersions：v1 零操作且拒绝 keepPrevious≠1', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-v1-noop');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final group = ModelGroup.paddle;
    final v0 = Directory('${base.path}/${group.deviceDir}/v0');
    v0.createSync(recursive: true);
    final asset = assetsFor(group).first;
    File('${v0.path}/${asset.fileName}').writeAsBytesSync(Uint8List(1));
    final v1Store = ModelAssetStore(base);
    expect(v1Store.pruneOldVersions(group), isEmpty);
    expect(v0.existsSync(), isTrue);
    expect(File('${v0.path}/${asset.fileName}').existsSync(), isTrue);
    // 固定签名：keepPrevious 只允许 1（无配置的价值=YAGNI）。
    final v3Store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 3});
    expect(v3Store.pruneOldVersions(group, keepPrevious: 2), isEmpty);
    expect(v0.existsSync(), isTrue);
  });

  test('T4 pruneOldVersions：.tmp/.bad 残片可清理，活跃版本目录不动', () async {
    final base = await Directory.systemTemp.createTemp('b4-t4-temp-bad');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final group = ModelGroup.egg2;
    // 只造 v0/v2 旧版 + v3 活跃版；v1=根路径别名，绝不伪造 v1/ 子目录。
    final versionDir = Directory('${base.path}/${group.deviceDir}/v0');
    versionDir.createSync(recursive: true);
    final recentDir = Directory('${base.path}/${group.deviceDir}/v2');
    recentDir.createSync(recursive: true);
    final asset = assetsFor(group).first;
    File('${versionDir.path}/${asset.fileName}.tmp').writeAsBytesSync(Uint8List(3));
    File('${versionDir.path}/${asset.fileName}.bad').writeAsBytesSync(Uint8List(3));
    File('${versionDir.path}/${asset.fileName}').writeAsBytesSync(Uint8List(3));
    File('${recentDir.path}/${asset.fileName}').writeAsBytesSync(Uint8List(3));
    final active = Directory('${base.path}/${group.deviceDir}/v3');
    active.createSync(recursive: true);
    File('${active.path}/${asset.fileName}').writeAsBytesSync(Uint8List(3));

    final store = ModelAssetStore(base, activeVersions: {for (final g in ModelGroup.values) g: 3});
    expect(store.groupDirsFor(1)[ModelGroup.values.indexOf(group)].path,
        '${base.path}/${group.deviceDir}', reason: 'v1 兼容别名仍落根路径');
    expect(store.groupDirsFor(2)[ModelGroup.values.indexOf(group)].path,
        recentDir.path, reason: '显式版本目录走 T1 versionDirFor 单一解析点');
    expect(store.groupDirs().map((d) => d.path),
        store.groupDirsFor(3).map((d) => d.path));
    expect(store.pruneOldVersions(group), [0]);
    expect(versionDir.existsSync(), isFalse);
    expect(recentDir.existsSync(), isTrue, reason: 'v2 是最近旧版须保留');
    expect(active.existsSync(), isTrue);
    expect(File('${active.path}/${asset.fileName}').existsSync(), isTrue);
  });

  test('#91：下载失败时 statusOf 再抛 IO 错，仍落失败终态', () async {
    final base = Directory('${tmp.path}/status_throw_base');
    base.createSync(recursive: true);
    final store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async =>
          throw StateError('network down'),
      assetStoreForTests: _ThrowingAssetStore(
          base, assetsFor(ModelGroup.egg2).first.fileName),
    );
    addTearDown(store.dispose);
    final first = assetsFor(ModelGroup.egg2).first;
    final states = <ModelDownloadState>[];
    final sub = store.states.listen(states.add);
    addTearDown(sub.cancel);
    store.start(ModelGroup.egg2);
    await store.states.firstWhere((s) => s.finished);
    final finalState = states.lastWhere((s) => s.finished);
    expect(finalState.isDownloading, isFalse);
    expect(finalState.isFailed, isTrue);
    expect(finalState.failedFileName, first.fileName,
        reason: '状态查询失败时回退清单首件，保证失败态必达');
  });
}


/// existsSync 真实抛错的 Directory，用于证明 activeVersionsFromDisk 的 catch 可达。
/// existsSync 正常、listSync 真实抛错的 Directory，专用于 prune 清理门；
/// 与活跃版本异常的 fake 分开，避免一个 fake 覆盖两条不同生产路径。
class _ListThrowingDirectory implements Directory {
  _ListThrowingDirectory(this.path);

  @override
  final String path;

  @override
  bool existsSync() => true;

  @override
  Future<bool> exists() async => true;

  @override
  Directory get absolute => this;

  @override
  Uri get uri => Uri.directory(path);

  @override
  bool get isAbsolute => true;

  @override
  Directory get parent => this;

  @override
  Future<Directory> create({bool recursive = false}) async => this;

  @override
  void createSync({bool recursive = false}) {}

  @override
  Future<Directory> createTemp([String? prefix]) async => this;

  @override
  Directory createTempSync([String? prefix]) => this;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async => this;

  @override
  void deleteSync({bool recursive = false}) {}

  @override
  Future<Directory> rename(String newPath) async => this;

  @override
  Directory renameSync(String newPath) => this;

  @override
  Future<String> resolveSymbolicLinks() async => path;

  @override
  String resolveSymbolicLinksSync() => path;

  @override
  FileStat statSync() => throw UnimplementedError();

  @override
  Future<FileStat> stat() async => throw UnimplementedError();

  @override
  Stream<FileSystemEvent> watch(
          {int events = FileSystemEvent.all, bool recursive = false}) =>
      const Stream.empty();

  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      throw FileSystemException('simulated list failure', path);

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) =>
      const Stream.empty();

  @override
  String toString() => '_ListThrowingDirectory($path)';
}

class _ExistsThrowingDirectory implements Directory {
  _ExistsThrowingDirectory(this.path);

  @override
  final String path;

  @override
  bool existsSync() => throw FileSystemException('simulated disk failure', path);

  @override
  Future<bool> exists() async => throw FileSystemException('simulated disk failure', path);

  @override
  Directory get absolute => this;

  @override
  Uri get uri => Uri.directory(path);

  @override
  bool get isAbsolute => true;

  @override
  Directory get parent => this;

  @override
  Future<Directory> create({bool recursive = false}) async => this;

  @override
  void createSync({bool recursive = false}) {}

  @override
  Future<Directory> createTemp([String? prefix]) async => this;

  @override
  Directory createTempSync([String? prefix]) => this;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async => this;

  @override
  void deleteSync({bool recursive = false}) {}

  @override
  Future<Directory> rename(String newPath) async => this;

  @override
  Directory renameSync(String newPath) => this;

  @override
  Future<String> resolveSymbolicLinks() async => path;

  @override
  String resolveSymbolicLinksSync() => path;

  @override
  Future<FileStat> stat() async => throw UnimplementedError();

  @override
  FileStat statSync() => throw UnimplementedError();

  @override
  Stream<FileSystemEvent> watch(
          {int events = FileSystemEvent.all, bool recursive = false}) =>
      const Stream.empty();

  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      throw FileSystemException('simulated disk failure', path);

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) =>
      const Stream.empty();

  @override
  String toString() => '_ExistsThrowingDirectory($path)';
}

class _ThrowingAssetStore extends ModelAssetStore {
  _ThrowingAssetStore(super.baseDir, this.expectedFileName);

  final String expectedFileName;

  @override
  ModelFileStatus statusOf(ModelAsset asset) {
    if (asset.fileName == expectedFileName) {
      throw FileSystemException('disk probe failed');
    }
    return super.statusOf(asset);
  }
}
