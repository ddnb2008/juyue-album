import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart'
    show uploadNeedsTranscode, tallUploadDecision;
import 'package:juyue_album/core/config/app_config.dart';

void main() {
  const longEdge = 1280;

  test('小 JPEG 头→不需转码', () {
    final head = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00]);
    expect(uploadNeedsTranscode(head, 674, longEdge), isFalse);
  });

  test('HEIF/HEIC 头（ftyp heic）→需转码', () {
    // 真实 HEIF 容器前 12 字节：00 00 00 1C 66 74 79 70 68 65 69 63
    final head = Uint8List.fromList([
      0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70,
      0x68, 0x65, 0x69, 0x63,
    ]);
    expect(uploadNeedsTranscode(head, 674, longEdge), isTrue);
  });

  test('小 PNG 头→不需转码', () {
    final head = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D]);
    expect(uploadNeedsTranscode(head, 512, longEdge), isFalse);
  });

  test('JPEG 头但长边>1280→需转码（尺寸触发）', () {
    final head = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
    expect(uploadNeedsTranscode(head, 1920, longEdge), isTrue);
  });

  test('空头→需转码（保守）', () {
    final head = Uint8List.fromList([]);
    expect(uploadNeedsTranscode(head, 640, longEdge), isTrue);
  });

  test('头短于 4 字节→需转码（保守）', () {
    final head = Uint8List.fromList([0xFF, 0xD8]);
    expect(uploadNeedsTranscode(head, 640, longEdge), isTrue);
  });

  group('tallUploadDecision 长图决策（2026-11-16 S3）', () {
    test('aspect 恰 2.0 → null（边界不触发）', () {
      // 673×1346 = 2.0 精确
      expect(tallUploadDecision(673, 1346, 1024, true), isNull);
    });

    test('aspect 2.01 → non-null（触发长图通道）', () {
      // 673×1353 ≈ 2.01
      final result = tallUploadDecision(673, 1353, 1024, true);
      expect(result, isNotNull);
      expect(result!.mode, 'original');
    });

    test('零宽/零高 → null（无效维度）', () {
      expect(tallUploadDecision(0, 1000, 1024, true), isNull);
      expect(tallUploadDecision(1000, 0, 1024, true), isNull);
    });

    test('非 JPEG → transcode（即使字节/像素合格）', () {
      // PNG 头，aspect 3.0
      final result = tallUploadDecision(500, 1500, 1024, false);
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
    });

    test('原图直传三条件：字节超 6MiB 上限 → transcode', () {
      final result = tallUploadDecision(
        673, 1353, AppConfig.enrichTallUploadCapBytes + 1, true);
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
    });

    test('原图直传三条件：像素超 18M → transcode', () {
      // 3000×6030 = 18.09M 像素，超 18M 预算
      final result = tallUploadDecision(3000, 6030, 1024, true);
      expect(result, isNotNull);
      expect(result!.mode, 'transcode');
    });

    test('targetLong 公式：min(long, 18M~/short)', () {
      // 1000×4000 = 4M 像素，在预算内 → targetLong = 4000
      final small = tallUploadDecision(1000, 4000, 1024, false);
      expect(small!.targetLong, 4000);

      // 2000×8000 = 16M 像素，在预算内 → targetLong = 8000
      final medium = tallUploadDecision(2000, 8000, 1024, false);
      expect(medium!.targetLong, 8000);

      // 3000×12000 = 36M 像素，超预算 → targetLong = 18M~/3000 = 6000
      final large = tallUploadDecision(3000, 12000, 1024, false);
      expect(large!.targetLong, 6000);
    });
  });
}
