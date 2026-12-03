/// T4 manifest 收口：全清单契约 + URL 前缀 + 未配置态优雅禁用（零请求）。
library;

import 'dart:io';

import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/ocr/paddle_ocr_native_service.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_model_paths.dart';
import 'package:juyue_album/features/settings/model_manage_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('manifest 对账', () {
    test('设备文件名与加载方期望逐一吻合（含视觉伴件不改名）', () async {
      final base = await Directory.systemTemp.createTemp('manifest-reconcile');
      addTearDown(() {
        if (base.existsSync()) base.deleteSync(recursive: true);
      });
      final space = (await ActiveModePrefs.space()).name;
      expect(ModelGroup.egg2.deviceDir, 'models/$space');

      final eggDir = Directory('${base.path}/${ModelGroup.egg2.deviceDir}');
      eggDir.createSync(recursive: true);
      final eggNames = assetsFor(ModelGroup.egg2).map((a) => a.fileName).toList();
      // local_model_paths.dart 两塔精确名 + eggTokenizerPath 分词器名。
      //
      // T26 完整性闸起，两塔头件不再接受占位字节：尺寸/内容与清单不符的件
      // 会被删并抛错（这是闸的正确行为，不是本测试要验的东西）。此处按
      // 清单尺寸稀疏写并用 shaOverrides 注入实际内容摘要，只为让解析点
      // 走到「返回路径」这一分支——本测试的断言对象是名字对账，不是闸。
      final shaOverrides = <String, String>{};
      for (final n in [
        'egg_vision_encoder_q4f16.onnx',
        'model_q4f16.onnx',
        'tokenizer.json',
      ]) {
        expect(eggNames, contains(n), reason: 'local_model_paths/tokenizer 期望 $n');
        final f = File('${eggDir.path}/$n');
        final raf = f.openSync(mode: FileMode.write);
        raf.truncateSync(
          modelManifest.firstWhere((a) => a.fileName == n).sizeBytes,
        );
        raf.closeSync();
        shaOverrides[n] = sha256.convert(f.readAsBytesSync()).toString();
      }
      final paths =
          await localModelPaths(baseDir: base, shaOverrides: shaOverrides);
      expect(paths, isNotNull);
      expect(paths!.vision, endsWith('/egg_vision_encoder_q4f16.onnx'));
      expect(paths.text, endsWith('/model_q4f16.onnx'));
      expect(await eggTokenizerPath(
            baseDir: base, shaOverrides: shaOverrides),
          endsWith('/tokenizer.json'));

      // 伴件名烤在图里（ONNX 相对模型路径解析）：仓库顶层名去 .onnx 加
      // _data = vision_encoder_q4f16.onnx_data，绝不带 egg_ 前缀。
      final vision = egg2Assets.firstWhere(
        (a) => a.fileName == 'egg_vision_encoder_q4f16.onnx',
      );
      expect(vision.repositoryPath, 'onnx/vision_encoder_q4f16.onnx');
      expect(eggNames, contains('vision_encoder_q4f16.onnx_data'));
      expect(eggNames, isNot(contains('egg_vision_encoder_q4f16.onnx_data')));
      expect(
        'vision_encoder_q4f16.onnx'.replaceAll(RegExp(r'\.onnx$'), '.onnx_data'),
        'vision_encoder_q4f16.onnx_data',
      );

      // 词表/锚点四门禁件与 active_mode/vocab_assets 源码精确名一致。
      final activeModeSrc =
          File('lib/features/local_mode/active_mode.dart').readAsStringSync();
      final vocabSrc =
          File('lib/features/local_mode/vocab_assets.dart').readAsStringSync();
      for (final n in [
        'egg_vocab_matrix.bin',
        'egg_vocab_list.json',
        'egg_anchors.bin',
        'tokenizer.json',
      ]) {
        expect(eggNames, contains(n));
        expect(activeModeSrc + vocabSrc, contains(n), reason: '加载方缺 $n');
      }

      // 组 B 三件与 PaddleOcrNativeService.missingModelFiles 精确名逐一对账
      // （集合对账：清单顺序与缺件表顺序各自服务不同消费面，不耦合）。
      final paddleNames = assetsFor(ModelGroup.paddle).map((a) => a.fileName).toList();
      expect(paddleNames.length, 3);
      expect(
        {...paddleNames},
        {...PaddleOcrNativeService.missingModelFiles(base.path)},
        reason: '组 B 清单 = OCR 加载方缺件表文件名',
      );
    });

    test('sizeBytes 与 P1 文档记载字节数逐件一致', () {
      final expected = <String, int>{
        'egg_vocab_matrix.bin': 14085120,
        'egg_vocab_list.json': 64832,
        'egg_anchors.bin': 24576,
        'tokenizer.json': 32170510,
        'ppocr_keys_v6_small_utf8.txt': 74947,
        'model_q4f16.onnx': 495298,
        'model_q4f16.onnx_data': 156862464,
        'egg_vision_encoder_q4f16.onnx': 150693,
        'vision_encoder_q4f16.onnx_data': 97614336,
        'PP-OCRv6_small_det.onnx': 9880512,
        'PP-OCRv6_small_rec.onnx': 21159378,
      };
      expect(modelManifest.length, 11);
      expect(assetsFor(ModelGroup.egg2).length, 8);
      expect(assetsFor(ModelGroup.paddle).length, 3);
      expect(totalBytesFor(ModelGroup.egg2), 301467829);
      expect(totalBytesFor(ModelGroup.paddle), 31114837);
      for (final a in modelManifest) {
        expect(a.sizeBytes, expected[a.fileName], reason: a.fileName);
        expect(a.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(a.url, startsWith('https://'));
      }
      // OSS 4 件 + ModelScope 7 件；组 B dict 与组 A 3 小件全走 OSS 基址。
      expect(modelManifest.where((a) => a.source == ModelSource.oss).length, 4);
      expect(modelManifest.where((a) => a.source == ModelSource.modelScope).length, 7);
      for (final a in modelManifest.where((a) => a.source == ModelSource.oss)) {
        expect(a.url, startsWith(ossModelBase));
      }
    });

    test('m17：清单 egg_anchors.bin 带 64 位 sha 与 24576 字节', () {
      final a =
          modelManifest.firstWhere((a) => a.fileName == 'egg_anchors.bin');
      expect(a.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(a.sizeBytes, 24576);
    });
  });

  group('manifest 全清单', () {
    test('OSS 基址定稿为已上线公共读前缀', () {
      expect(ossModelBase, 'https://enrich-cache.oss-cn-shanghai.aliyuncs.com/model-dist/');
      expect(modelScopeBase, 'https://modelscope.cn/api/v1/models/');
    });

    test('路径/sha/url 逐件非空且落盘目录正确', () {
      expect(modelManifest.length, 11);
      for (final a in modelManifest) {
        expect(a.fileName, isNotEmpty);
        expect(a.repositoryPath, isNotEmpty);
        expect(a.devicePath, '${a.group.deviceDir}/${a.fileName}');
        expect(a.devicePath, startsWith(a.group.deviceDir));
        expect(a.url, isNotEmpty);
        expect(a.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: a.fileName);
        expect(a.sizeBytes, greaterThan(0), reason: a.fileName);
      }
      expect(ModelGroup.egg2.deviceDir, 'models/egg2');
      expect(ModelGroup.paddle.deviceDir, 'paddle_models');
    });

    test('两组文件数 8/3，OSS 4 件走前缀、ModelScope 7 件走 api/v1 repo 契约', () {
      expect(assetsFor(ModelGroup.egg2).length, 8);
      expect(assetsFor(ModelGroup.paddle).length, 3);
      final oss = modelManifest.where((a) => a.source == ModelSource.oss).toList();
      final scope = modelManifest.where((a) => a.source == ModelSource.modelScope).toList();
      expect(oss.length, 4);
      expect(scope.length, 7);
      for (final a in oss) {
        expect(a.url, startsWith('$ossModelBase${a.repositoryPath}'), reason: a.fileName);
      }
      for (final a in scope) {
        expect(a.url, startsWith(modelScopeBase), reason: a.fileName);
        expect(a.url, contains('/repo?FilePath=${a.repositoryPath}&Revision=master'),
            reason: a.fileName);
        expect(Uri.parse(a.url).host, 'modelscope.cn');
      }
    });

    test('组 B 三件 URL 定稿：字典走 OSS，det/rec 各走 PaddlePaddle 官方仓', () {
      final paddle = assetsFor(ModelGroup.paddle);
      expect(paddle[0].fileName, 'ppocr_keys_v6_small_utf8.txt');
      expect(paddle[0].url, '$ossModelBase${paddle[0].repositoryPath}');
      expect(paddle[1].url,
          '${modelScopeBase}PaddlePaddle/PP-OCRv6_small_det_onnx/repo?FilePath=inference.onnx&Revision=master');
      expect(paddle[2].url,
          '${modelScopeBase}PaddlePaddle/PP-OCRv6_small_rec_onnx/repo?FilePath=inference.onnx&Revision=master');
      expect(paddle[1].fileName, 'PP-OCRv6_small_det.onnx');
      expect(paddle[2].fileName, 'PP-OCRv6_small_rec.onnx');
      expect(paddle[1].repositoryPath, 'inference.onnx');
      expect(paddle[2].repositoryPath, 'inference.onnx');
    });

    test('配置齐备时两组均可下载（非空真值，非永真断言）', () {
      for (final group in ModelGroup.values) {
        expect(groupUnavailableReason(group), isNull, reason: group.name);
      }
    });

    test('源基址留空：受影响组禁用并给出中文原因', () {
      for (final group in ModelGroup.values) {
        expect(groupUnavailableReason(group, ossBase: ''),
            'OSS 模型下载源未配置，该组暂不可下载，请稍后更新应用。');
        expect(groupUnavailableReason(group, scopeBase: ''),
            'ModelScope 下载源未配置，该组暂不可下载，请稍后更新应用。');
      }
    });
  });

  group('未配置态不发请求', () {
    test('store.start 在未配置组上直接拒绝，执行体零调用', () {
      final base = Directory.systemTemp.createTempSync('manifest-unconfigured');
      addTearDown(() {
        if (base.existsSync()) base.deleteSync(recursive: true);
      });
      var runs = 0;
      final store = ModelDownloadStore.configure(
        baseDir: base,
        runnerForTests: (group, token, emit) async => runs++,
        unavailableReasonForTests: (group) => 'OSS 模型下载源未配置，该组暂不可下载，请稍后更新应用。',
      );
      addTearDown(store.dispose);
      for (final group in ModelGroup.values) {
        store.start(group);
      }
      expect(runs, 0, reason: '未配置态不得发起任何下载');
      expect(store.current.isDownloading, isFalse);
    });
  });

  group('管理页未配置态', () {
    testWidgets('两组的下载钮禁用并显示中文原因', (tester) async {
      final base = Directory.systemTemp.createTempSync('manifest-unconfigured-ui');
      addTearDown(() {
        if (base.existsSync()) base.deleteSync(recursive: true);
      });
      var runs = 0;
      final store = ModelDownloadStore.configure(
        baseDir: base,
        runnerForTests: (group, token, emit) async => runs++,
        unavailableReasonForTests: (group) => 'OSS 模型下载源未配置，该组暂不可下载，请稍后更新应用。',
      );
      addTearDown(store.dispose);
      await tester.pumpWidget(MaterialApp(home: ModelManagePage(store: store)));
      await tester.pumpAndSettle();

      const reason = 'OSS 模型下载源未配置，该组暂不可下载，请稍后更新应用。';
      Finder cardWith(String total) => find.ancestor(
            of: find.textContaining(total),
            matching: find.byType(Card),
          );
      void expectDisabled(Finder card) {
        expect(find.descendant(of: card, matching: find.text(reason)), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                  find.descendant(of: card, matching: find.byType(FilledButton)))
              .onPressed,
          isNull,
        );
      }

      await tester.pumpWidget(MaterialApp(home: ModelManagePage(store: store)));
      await tester.pumpAndSettle();

      // 组 A 卡片在首屏；组 B 卡片须滚动进 ListView 才构建。
      expectDisabled(cardWith('合计 301.5 MB'));
      await tester.scrollUntilVisible(
        find.textContaining('合计 31.1 MB'), 200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expectDisabled(cardWith('合计 31.1 MB'));
      expect(runs, 0, reason: '禁用态不得发起任何下载');
    });
  });

  group('版本路径解析（T1）', () {
    test('v1 devicePathForVersion 逐件等于旧 devicePath', () {
      for (final a in modelManifest) {
        expect(a.devicePathForVersion(1), a.devicePath, reason: a.fileName);
      }
    });

    test('v2 落 {group.deviceDir}/v2，文件名不变', () {
      for (final a in modelManifest) {
        expect(
          a.devicePathForVersion(2),
          '${a.group.deviceDir}/v2/${a.fileName}',
          reason: a.fileName,
        );
      }
      final egg = modelManifest.firstWhere((a) => a.group == ModelGroup.egg2);
      final paddle = modelManifest.firstWhere((a) => a.group == ModelGroup.paddle);
      expect(egg.devicePathForVersion(2), 'models/egg2/v2/${egg.fileName}');
      expect(paddle.devicePathForVersion(2), 'paddle_models/v2/${paddle.fileName}');
    });

    test('normalizedNameFor 两组值固定', () {
      expect(normalizedNameFor(ModelGroup.egg2), 'egg2');
      expect(normalizedNameFor(ModelGroup.paddle), 'paddle');
    });

    test('installedVersions 只读目录名：空目录=[]，混散文件 v1+v2+v10 升序去重', () {
      final base = Directory.systemTemp.createTempSync('manifest-ver-dirs');
      addTearDown(() {
        if (base.existsSync()) base.deleteSync(recursive: true);
      });
      for (final group in ModelGroup.values) {
        expect(installedVersions(group, base), isEmpty);
      }
      final eggDir = Directory('${base.path}/${ModelGroup.egg2.deviceDir}');
      eggDir.createSync(recursive: true);
      for (final n in ['v1', 'v2', 'v10', 'v2', 'vx', 'v']) {
        Directory('${eggDir.path}/$n').createSync();
      }
      for (final n in ['v3.tmp', 'v4.bad', 'loose.bin', '.tmp']) {
        File('${eggDir.path}/$n').writeAsStringSync('x');
      }
      expect(installedVersions(ModelGroup.egg2, base), [1, 2, 10]);
      expect(installedVersions(ModelGroup.paddle, base), isEmpty);
      // 逐组活跃版本：egg2 混 v1+v2+v10 取最大=10，未建目录的 paddle 恒 1。
      expect(activeVersionsFromInstalledDirs(base)[ModelGroup.egg2], 10);
      expect(activeVersionsFromInstalledDirs(base)[ModelGroup.paddle], 1);
      final empty = Directory.systemTemp.createTempSync('manifest-ver-empty');
      addTearDown(() {
        if (empty.existsSync()) empty.deleteSync(recursive: true);
      });
      expect(activeVersionsFromInstalledDirs(empty)[ModelGroup.paddle], 1);
      Directory('${empty.path}/${ModelGroup.paddle.deviceDir}/v0').createSync(recursive: true);
      Directory('${empty.path}/${ModelGroup.paddle.deviceDir}/v2').createSync(recursive: true);
      // 仅 paddle 建 v0+v2：egg2 仍 1（R-F2 分组隔离）。
      final partial = activeVersionsFromInstalledDirs(empty);
      expect(partial[ModelGroup.paddle], 2);
      expect(partial[ModelGroup.egg2], 1);
    });

    test('version 默认 1 且 11 件全为 1', () {
      expect(modelManifest.length, 11);
      for (final a in modelManifest) {
        expect(a.version, 1, reason: a.fileName);
      }
      final custom = ModelAsset(
        group: ModelGroup.egg2,
        fileName: 'synthetic.bin',
        repositoryPath: 'synthetic.bin',
        url: 'http://127.0.0.1/synthetic.bin',
        sizeBytes: 4,
        sha256: '0' * 64,
        source: ModelSource.oss,
      );
      expect(custom.version, 1);
    });

    test('旧消费面 11 个 fileName 集合逐件不变', () {
      const expectedNames = <String>{
        'egg_vocab_matrix.bin',
        'egg_vocab_list.json',
        'egg_anchors.bin',
        'tokenizer.json',
        'model_q4f16.onnx',
        'model_q4f16.onnx_data',
        'egg_vision_encoder_q4f16.onnx',
        'vision_encoder_q4f16.onnx_data',
        'ppocr_keys_v6_small_utf8.txt',
        'PP-OCRv6_small_det.onnx',
        'PP-OCRv6_small_rec.onnx',
      };
      expect(modelManifest.map((a) => a.fileName).toSet(), expectedNames);
      expect(modelManifest.map((a) => a.fileName).toList().length, 11);
    });
  });

}
