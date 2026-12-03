import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/core/utils/phash.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('tallTopCropThumbFromScaled 集成测试', () {
    late Directory thumbsDir;

    setUp(() async {
      final testDir = Directory.current.path;
      thumbsDir = Directory(p.join(testDir, '.test_thumbs_${DateTime.now().millisecondsSinceEpoch}'));
      await thumbsDir.create(recursive: true);
    });

    tearDown(() async {
      if (await thumbsDir.exists()) {
        await thumbsDir.delete(recursive: true);
      }
    });

    test('合成 1:6 竖图 → 产物 512×1024', () async {
      // 创建 180×1080 竖图（1:6 比例）
      final srcImg = img.Image(width: 180, height: 1080);
      for (var y = 0; y < 1080; y++) {
        for (var x = 0; x < 180; x++) {
          // 顶部区域用红色标记，验证裁切位置
          final inTop = y < 360;
          final c = inTop ? 200 : 50;
          srcImg.setPixelRgb(x, y, c, 0, 0);
        }
      }

      // 手动缩放到 512 宽度（模拟 FlutterImageCompress 输出）
      final scaled = img.copyResize(srcImg, width: 512);
      final scaledBytes = Uint8List.fromList(img.encodeJpg(scaled, quality: 85));

      final thumbBytes = await tallTopCropThumbFromScaled(
        scaled: scaledBytes,
        targetW: 512,
        targetH: 1024,
        orientation: 1,
      );

      final decoded = img.decodeImage(thumbBytes);
      expect(decoded, isNotNull);
      expect(decoded!.width, 512);
      expect(decoded.height, 1024);

      // 验证裁切来自顶部区域（红色应占主导）
      var redPixels = 0;
      var darkPixels = 0;
      for (var y = 0; y < decoded.height; y++) {
        for (var x = 0; x < decoded.width; x++) {
          final pixel = decoded.getPixel(x, y);
          final r = pixel.r.toInt();
          if (r > 150) redPixels++;
          if (r < 80) darkPixels++;
        }
      }
      // 顶部裁切应为红色主导（原图顶部 1/3 红色）
      expect(redPixels, greaterThan(darkPixels * 2));
    });

    test('同一长图二次处理 pHash 稳定（重扫模拟）', () async {
      final srcImg = img.Image(width: 180, height: 1080);
      for (var y = 0; y < 1080; y++) {
        for (var x = 0; x < 180; x++) {
          final c = (x + y) % 256;
          srcImg.setPixelRgb(x, y, c, c, c);
        }
      }

      final scaled = img.copyResize(srcImg, width: 512);
      final scaledBytes = Uint8List.fromList(img.encodeJpg(scaled, quality: 85));

      // 第一次
      final thumb1 = await tallTopCropThumbFromScaled(
        scaled: scaledBytes,
        targetW: 512,
        targetH: 1024,
        orientation: 1,
      );
      final hash1 = computePhash(img.decodeImage(thumb1)!);

      // 第二次（相同输入）
      final thumb2 = await tallTopCropThumbFromScaled(
        scaled: scaledBytes,
        targetW: 512,
        targetH: 1024,
        orientation: 1,
      );
      final hash2 = computePhash(img.decodeImage(thumb2)!);

      expect(hash1, hash2);
    });

    test('crop 基准与 preserve-aspect 基准 pHash 不同（证明切换生效）', () async {
      final srcImg = img.Image(width: 180, height: 1080);
      for (var y = 0; y < 1080; y++) {
        for (var x = 0; x < 180; x++) {
          final c = (x * 2 + y) % 256;
          srcImg.setPixelRgb(x, y, c, c, c);
        }
      }

      // Crop 基准缩略图
      final scaled = img.copyResize(srcImg, width: 512);
      final scaledBytes = Uint8List.fromList(img.encodeJpg(scaled, quality: 85));
      final cropBytes = await tallTopCropThumbFromScaled(
        scaled: scaledBytes,
        targetW: 512,
        targetH: 1024,
        orientation: 1,
      );
      final cropHash = computePhash(img.decodeImage(cropBytes)!);

      // Preserve-aspect 基准缩略图（旧路径：长边 512）
      final legacyImg = img.copyResize(srcImg, height: 512);
      final legacyBytes = Uint8List.fromList(img.encodeJpg(legacyImg, quality: 85));
      final legacyHash = computePhash(img.decodeImage(legacyBytes)!);

      // 两种基准的 pHash 必须不同
      expect(cropHash, isNot(equals(legacyHash)));
    });
  });
}
