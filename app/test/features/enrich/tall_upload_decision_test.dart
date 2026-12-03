// 长图上传决策测试（2026-11-16 S3）：验证 tallUploadDecision / tallTargetLong 纯函数
import 'dart:typed_data';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart'
    show tallUploadDecision, tallTargetLong, isJpegHead;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isJpegHead JPEG 头判定', () {
    test('标准 JPEG 头 FF D8 FF → true', () {
      final head = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00]);
      expect(isJpegHead(head), isTrue);
    });

    test('PNG 头 → false', () {
      final head = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D]);
      expect(isJpegHead(head), isFalse);
    });

    test('空头 → false', () {
      final head = Uint8List.fromList([]);
      expect(isJpegHead(head), isFalse);
    });

    test('短于 3 字节 → false', () {
      final head = Uint8List.fromList([0xFF, 0xD8]);
      expect(isJpegHead(head), isFalse);
    });
  });

  group('tallTargetLong 像素预算封顶', () {
    test('long 小于预算封顶 → 返回 long', () {
      // 1353 < 18M ~/ 673 = 26745 → 返回 1353
      expect(tallTargetLong(1353, 673), 1353);
    });

    test('long 大于预算封顶 → 返回 18M ~/ short', () {
      // 12000 > 18M ~/ 3000 = 6000 → 返回 6000
      expect(tallTargetLong(12000, 3000), 6000);
    });

    test('long 恰等于预算封顶 → 返回 long', () {
      // 6000 == 18M ~/ 3000 = 6000 → 返回 6000（< 不成立）
      expect(tallTargetLong(6000, 3000), 6000);
    });
  });

  group('tallUploadDecision 长图决策集成', () {
    test('长图小 JPEG 原图直传：aspect>2.0 + JPEG + ≤6MiB + ≤18M像素', () {
      // 673×1353 = 910K 像素，aspect ≈ 2.01
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(673, 1353, 1024, isJpegHead(jpegHead));
      expect(result, isNotNull);
      expect(result!.mode, 'original');
      expect(result.targetLong, 1353); // 原图长边
    });

    test('长图超像素预算转码：aspect>2.0 + 像素>18M', () {
      // 3000×12000 = 36M 像素，超 18M 预算
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(3000, 12000, 1024, isJpegHead(jpegHead));
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
      // targetLong = min(12000, 18M ~/ 3000) = min(12000, 6000) = 6000
      expect(result.targetLong, 6000);
    });

    test('长图超字节上限转码：aspect>2.0 + 字节>6MiB', () {
      // 673×1353 = 910K 像素，但字节 > 6MiB（enrichTallUploadCapBytes）
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(
        673, 1353, AppConfig.enrichTallUploadCapBytes + 1, isJpegHead(jpegHead));
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
      // targetLong = min(1353, 18M ~/ 673) = min(1353, 26745) = 1353
      expect(result.targetLong, 1353);
    });

    test('非长图路径：aspect≤2.0 → null（走旧 1280 转码）', () {
      // 1920×1080 = 2.07M 像素，aspect ≈ 1.78 < 2.0
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(1920, 1080, 1024, isJpegHead(jpegHead));
      expect(result, isNull); // 走旧路径
    });

    test('非 JPEG 长图转码：aspect>2.0 + 非 JPEG', () {
      // PNG 头，aspect = 3.0
      final pngHead = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]);
      final result = tallUploadDecision(1000, 3000, 1024, isJpegHead(pngHead));
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
      // targetLong = min(3000, 18M ~/ 1000) = min(3000, 18000) = 3000
      expect(result.targetLong, 3000);
    });

    test('无效维度：w=0 或 h=0 → null', () {
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      expect(tallUploadDecision(0, 1000, 1024, isJpegHead(jpegHead)), isNull);
      expect(tallUploadDecision(1000, 0, 1024, isJpegHead(jpegHead)), isNull);
    });

    test('边界 case：aspect 恰 2.0 → null', () {
      // 1000×2000 = 2M 像素，aspect = 2.0 精确
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(1000, 2000, 1024, isJpegHead(jpegHead));
      expect(result, isNull); // ≤2.0 不触发
    });

    test('targetLong 公式验证：min(long, 18M~/short)', () {
      // 2000×8000 = 16M 像素，在预算内，JPEG，1024 字节 < 6MiB
      // 满足所有 original 条件，应走 original
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(2000, 8000, 1024, isJpegHead(jpegHead));
      expect(result, isNotNull);
      expect(result!.mode, 'original');
      expect(result.targetLong, 8000); // 原图长边
    });

    test('targetLong 公式验证：超预算时按 18M~/short 封顶', () {
      // 4000×16000 = 64M 像素，超 18M 预算
      final jpegHead = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final result = tallUploadDecision(4000, 16000, 1024, isJpegHead(jpegHead));
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
      // targetLong = min(16000, 18M ~/ 4000) = min(16000, 4500) = 4500
      expect(result.targetLong, 4500);
    });
  });
}
