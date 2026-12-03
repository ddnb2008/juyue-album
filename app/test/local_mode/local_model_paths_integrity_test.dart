import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/data/model_store/model_integrity.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_model_paths.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T26 本地模式模型完整性校验扩面（E19 收尾）：解析点闸同时拦
/// 「同尺寸损坏」与「尺寸不符坏件」，缺件仍走既有返回 null 路径。
/// sha 期望值经 [localModelPaths]/[eggTokenizerPath] 的测试注入缝对账
/// （生产恒走 modelManifest）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late String modelDirPath;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await ActiveModePrefs.setActiveMode(ActiveMode.local);
    tempDir = await Directory.systemTemp.createTemp('local_model_integrity');
    final space = await ActiveModePrefs.space();
    modelDirPath = '${tempDir.path}/models/${space.name}';
    await Directory(modelDirPath).create(recursive: true);
    ModelIntegrity.resetMemo();
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Uint8List bytesOf(int length) {
    final b = Uint8List(length);
    for (var i = 0; i < length; i++) {
      b[i] = (i * 31 + 7) & 0xFF;
    }
    return b;
  }

  void writeAsset(String name, Uint8List bytes) {
    File('$modelDirPath/$name').writeAsBytesSync(bytes);
  }

  int manifestSize(String name) =>
      modelManifest.firstWhere((a) => a.fileName == name).sizeBytes;

  /// 稀疏写：.onnx_data / tokenizer 单件 156MB/97MB/32MB，用 truncate
  /// 撑到清单尺寸而不分配同等内存（内容全零，sha 与清单必不符）。
  void writeSparseAsset(String name) {
    final raf = File('$modelDirPath/$name').openSync(mode: FileMode.write);
    raf.truncateSync(manifestSize(name));
    raf.closeSync();
  }

  /// 两塔头件按清单尺寸写齐并按实际内容注入 sha；伴件不写 = 既有
  /// 「未下载完」降级路径（_verifyManifestSha 对缺件早退）。
  Map<String, String> writeGoodHeads() {
    final overrides = <String, String>{};
    for (final name in [
      'egg_vision_encoder_q4f16.onnx',
      'model_q4f16.onnx',
    ]) {
      final b = bytesOf(manifestSize(name));
      writeAsset(name, b);
      overrides[name] = sha256.convert(b).toString();
    }
    return overrides;
  }

  Matcher sizeMismatch(String name) => throwsA(isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(contains(name), contains('大小与清单不符')),
      ));

  group('localModelPaths 完整性闸', () {
    test('同尺寸内容损坏 → StateError 拦截，不返回路径', () async {
      final overrides = writeGoodHeads();
      final bad = bytesOf(manifestSize('model_q4f16.onnx'));
      bad[0] = (bad[0] + 1) & 0xFF;
      writeAsset('model_q4f16.onnx', bad);
      await expectLater(
        localModelPaths(baseDir: tempDir, shaOverrides: overrides),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('内容与清单不一致'),
        )),
      );
    });

    test('伴件 .onnx_data 同尺寸损坏 → StateError 拦截', () async {
      final overrides = writeGoodHeads();
      // 外部数据才是权重本体，伴件名拼错会让闸死掉，此测试锁名字与接线。
      writeSparseAsset('vision_encoder_q4f16.onnx_data');
      overrides['vision_encoder_q4f16.onnx_data'] = '0' * 64; // 期望值故意错
      await expectLater(
        localModelPaths(baseDir: tempDir, shaOverrides: overrides),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('vision_encoder_q4f16.onnx_data'),
        )),
      );
    });

    test('内容正确（sha 对账一致）→ 返回路径', () async {
      final overrides = writeGoodHeads();
      final paths =
          await localModelPaths(baseDir: tempDir, shaOverrides: overrides);
      expect(paths, isNotNull);
      expect(paths!.vision, '$modelDirPath/egg_vision_encoder_q4f16.onnx');
      expect(paths.text, '$modelDirPath/model_q4f16.onnx');
    });

    test('文件缺失 → 返回 null（既有行为不变，不新增崩溃）', () async {
      expect(await localModelPaths(baseDir: tempDir), isNull);
    });

    test('尺寸不符 → 删件并抛错，不送进 ORT', () async {
      final overrides = writeGoodHeads();
      final bad = File('$modelDirPath/egg_vision_encoder_q4f16.onnx');
      bad.writeAsBytesSync(bytesOf(11));
      await expectLater(
        localModelPaths(baseDir: tempDir, shaOverrides: overrides),
        sizeMismatch('egg_vision_encoder_q4f16.onnx'),
      );
      expect(bad.existsSync(), isFalse,
          reason: '坏件已删，下载器按缺件重取，不再被 ORT 直读');
    });

    test('伴件尺寸不符 → 删件并抛错（.onnx_data 同走尺寸闸）', () async {
      final overrides = writeGoodHeads();
      final bad = File('$modelDirPath/vision_encoder_q4f16.onnx_data');
      bad.writeAsBytesSync(bytesOf(11));
      await expectLater(
        localModelPaths(baseDir: tempDir, shaOverrides: overrides),
        sizeMismatch('vision_encoder_q4f16.onnx_data'),
      );
      expect(bad.existsSync(), isFalse,
          reason: '截断的外部数据不得留给 ORT 部分载入');
    });
  });

  group('eggTokenizerPath 完整性闸', () {
    test('tokenizer 同尺寸损坏 → StateError 拦截', () async {
      writeSparseAsset('tokenizer.json');
      await expectLater(
        eggTokenizerPath(baseDir: tempDir),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('内容与清单不一致'),
        )),
      );
    });

    test('tokenizer 尺寸不符 → 删件并抛错', () async {
      final bad = File('$modelDirPath/tokenizer.json');
      bad.writeAsBytesSync(bytesOf(11));
      await expectLater(
        eggTokenizerPath(baseDir: tempDir),
        sizeMismatch('tokenizer.json'),
      );
      expect(bad.existsSync(), isFalse,
          reason: '冒充件/截断件不得送进 HfTokenizer');
    });

    test('tokenizer 缺失 → 返回 null（既有行为不变）', () async {
      expect(await eggTokenizerPath(baseDir: tempDir), isNull);
    });
  });
}
