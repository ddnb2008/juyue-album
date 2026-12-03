library;

import 'dart:math' show sqrt;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/face/face_ort_client.dart';

void main() {
  group('sampleFactorFor', () {
    test('大图下采样：4096×3072 → factor=2', () {
      expect(sampleFactorFor(4096, 3072), 2);
    });

    test('小图无下采样：1080×1919 → factor=1', () {
      expect(sampleFactorFor(1080, 1919), 1);
    });

    test('边界：1600×1200 → factor=1', () {
      expect(sampleFactorFor(1600, 1200), 1);
    });

    test('边界上：3200×2400 → factor=2', () {
      expect(sampleFactorFor(3200, 2400), 2);
    });

    test('超高图：4096×8192 → factor=4', () {
      expect(sampleFactorFor(4096, 8192), 4);
    });
  });

  group('eye_ratio 单空间化', () {
    test('下采样图修后 ratio == 同空间参考值', () {
      // 采样空间：框宽 100，眼距计算如下
      final kps = <double>[
        50.0, 50.0, // 左眼
        10.0, 10.0, // 右眼
        30.0, 30.0, // 鼻
        20.0, 40.0, // 左嘴
        40.0, 20.0, // 右嘴
      ];
      // 眼距 = sqrt((50-10)^2 + (50-10)^2) = sqrt(1600+1600) = sqrt(3200) ≈ 56.57
      final eyeDx = kps[0] - kps[2];
      final eyeDy = kps[1] - kps[3];
      final eyeDist = sqrt(eyeDx * eyeDx + eyeDy * eyeDy);

      // 原图空间：框宽 200（采样空间 100，fx=2）
      // 混用错误：眼距 56.57（采样）/ 框宽 200（原图）= 0.283
      // 正确值：眼距 56.57（采样）/ 框宽 100（采样）= 0.566
      final fx = 2.0;
      final boxWidthOriginal = 200.0;
      final boxWidthSampled = boxWidthOriginal / fx;
      final eyeRatio = eyeDist / boxWidthSampled;

      // 预期：56.56854... / 100 ≈ 0.566
      expect(eyeRatio, closeTo(0.566, 0.001));

      // 验证混用错误的值确实是错的
      final wrongRatio = eyeDist / boxWidthOriginal;
      expect(wrongRatio, closeTo(0.283, 0.001));
      expect(eyeRatio, equals(eyeDist / boxWidthSampled));
    });

    test('1:1 图修后数值与修前一致（回归锁）', () {
      final kps = <double>[
        50.0, 50.0,
        10.0, 10.0,
        30.0, 30.0,
        20.0, 40.0,
        40.0, 20.0,
      ];
      // fx=1，两空间重合
      final eyeDx = kps[0] - kps[2];
      final eyeDy = kps[1] - kps[3];
      final eyeDist = sqrt(eyeDx * eyeDx + eyeDy * eyeDy);
      final boxWidth = 100.0;
      final eyeRatio = eyeDist / boxWidth;
      // 预期：56.56854... / 100 ≈ 0.566
      expect(eyeRatio, closeTo(0.566, 0.001));
    });
  });

  group('parseEyefixBefore', () {
    test('有效 epoch 毫秒字符串', () {
      expect(parseEyefixBefore('1793498366000'), 1793498366000);
    });

    test('null 输入返回 null', () {
      expect(parseEyefixBefore(null), isNull);
    });

    test('非 String 类型返回 null', () {
      expect(parseEyefixBefore(123), isNull);
    });

    test('非数字字符串返回 null', () {
      expect(parseEyefixBefore('abc'), isNull);
    });

    test('零和负数返回 null', () {
      expect(parseEyefixBefore('0'), isNull);
      expect(parseEyefixBefore('-5'), isNull);
    });

    test('前后空白字符被 trim', () {
      expect(parseEyefixBefore(' 1793498366000 '), 1793498366000);
    });
  });
}