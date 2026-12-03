/// PP-OCR 模型外部供料（2026-11-08 退出 APK 批 T1）测试面。
///
/// 覆盖：缺件判定纯函数（全部缺/部分缺/齐全）+ R2 契约（缺模型时
/// recognize 恒返 failed 不抛，上层 MlKit 回落）+ R3 契约（autotune
/// 零成功=无信号，保持默认 2×2 且不落档）。
///
/// 不触平台通道：路径 provider / paddle 引擎在测试环境不可用即抛，
/// 恰好等价于「缺模型」路径（recognize catch-all 转 failed）。
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/model_store/model_integrity.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/ocr/ocr_perf.dart';
import 'package:juyue_album/data/ocr/paddle_ocr_native_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('PaddleOcrNativeService.missingModelFiles（供料缺件判定）', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('paddle-models-test');
    });
    tearDown(() async {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    Future<void> touch(List<String> names) async {
      for (final n in names) {
        File('${tmp.path}/$n').writeAsStringSync('stub');
      }
    }

    test('空目录：三个缺件名全部列出', () {
      expect(
        PaddleOcrNativeService.missingModelFiles(tmp.path),
        [
          'PP-OCRv6_small_det.onnx',
          'PP-OCRv6_small_rec.onnx',
          'ppocr_keys_v6_small_utf8.txt',
        ],
      );
    });

    test('部分缺件：只列缺的那件', () async {
      await touch(['PP-OCRv6_small_det.onnx', 'ppocr_keys_v6_small_utf8.txt']);
      expect(
        PaddleOcrNativeService.missingModelFiles(tmp.path),
        ['PP-OCRv6_small_rec.onnx'],
      );
    });

    test('三件齐全：空表（可启动）', () async {
      await touch([
        'PP-OCRv6_small_det.onnx',
        'PP-OCRv6_small_rec.onnx',
        'ppocr_keys_v6_small_utf8.txt',
      ]);
      expect(PaddleOcrNativeService.missingModelFiles(tmp.path), isEmpty);
    });
  });

  test('缺模型时 recognize 不抛异常，返回 failed（MlKit 回落契约，R2）',
      () async {
    final svc = PaddleOcrNativeService();
    // 测试环境：供料目录不可解析/引擎不可用 → catch-all 转 failed。
    final r = await svc.recognize(
      File('/nonexistent/paddle-supply-test.jpg'),
      width: 10,
      height: 10,
    );
    expect(r.status, 'failed');
  });

  test('autotune 全部识别失败 → 保持默认 2×2 且不落档（R3）', () async {
    SharedPreferences.setMockInitialValues({});
    final r = await OcrPerf.autotune(
      [File('/nonexistent/paddle-autotune-sample.jpg')],
      poolSizes: const [1],
    );
    expect(r.pool, 2);
    expect(r.threads, 2);
    // 未持久化：供料后可重新自测（落档会永久钉死假档位）。
    expect(await OcrPerf.load(), isNull);
  });


  test('供料三件名与清单逐一对得上（门是活线不是空转）', () {
    // _stageModels 按名查 paddleAssets，查不到就 continue——名字漂移会让
    // 完整性闸静默变空转。此处锁死三条供料名都在清单里且 sha 非空。
    final byName = {for (final a in paddleAssets) a.fileName: a};
    for (final n in [
      'PP-OCRv6_small_det.onnx',
      'PP-OCRv6_small_rec.onnx',
      'ppocr_keys_v6_small_utf8.txt',
    ]) {
      expect(byName[n], isNotNull, reason: '$n 不在 paddleAssets：完整性闸将静默空转');
      expect(byName[n]!.sha256, hasLength(64));
    }
  });

  group('paddle 三件消费前完整性闸（安全镜 F1）', () {
    late Directory tmp;
    late ModelAsset dict;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('paddle-integrity');
      // 字典件 74,947 B——三件里最小，用它锁判据不需要哈希 20MB 权重。
      dict = paddleAssets
          .firstWhere((a) => a.fileName == 'ppocr_keys_v6_small_utf8.txt');
    });
    tearDown(() async {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('尺寸不符：删件并抛「不完整」，不送进 ORT', () async {
      final f = File('${tmp.path}/PP-OCRv6_small_det.onnx')
        ..writeAsBytesSync(List.filled(128, 7));
      await expectLater(
        ModelIntegrity.verifyAsset(f, paddleAssets
            .firstWhere((a) => a.fileName == 'PP-OCRv6_small_det.onnx')),
        throwsA(isA<StateError>().having(
            (e) => e.message, 'message', contains('大小与清单不符'))),
      );
      expect(f.existsSync(), isFalse, reason: '坏件必须删掉，否则下载器按尺寸永远判 ready');
    });

    test('同尺寸但内容不符：抛「校验失败」，不静默放行', () async {
      final f = File('${tmp.path}/ppocr_keys_v6_small_utf8.txt')
        ..writeAsBytesSync(List.filled(dict.sizeBytes, 1));
      await expectLater(
        ModelIntegrity.verifyAsset(f, dict),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('内容与清单不一致'))),
      );
    });

    test('内容与 sha 相符：放行；缺件返回 false（不扩权）', () async {
      final body = List.generate(dict.sizeBytes, (i) => i % 251);
      final f = File('${tmp.path}/ppocr_keys_v6_small_utf8.txt')
        ..writeAsBytesSync(body);
      expect(
        await ModelIntegrity.verifyAsset(f, dict,
            shaOverride: sha256.convert(body).toString()),
        isTrue,
      );
      expect(
        await ModelIntegrity.verifyAsset(
            File('${tmp.path}/not-downloaded.txt'), dict),
        isFalse,
        reason: '缺件走既有缺件 ritual，本闸不得把「未下载」当坏件',
      );
    });
  });
}
