import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart';

import 'package:juyue_album/core/utils/math_ext.dart';
import 'package:juyue_album/core/utils/phash.dart';

/// pHash 性质测试（M5 去重依赖的鲁棒性边界）。
///
/// 纯渐变图可手推 DCT 结构：水平渐变能量只在 ky=0 行（8 bit），
/// 垂直渐变只在 kx=0 列（8 bit，DC 重叠 1 bit）→ 距离恰为 14；
/// 平坦图全系数为 0 → hash 恒 0（退化但确定）。
void main() {
  /// 线性灰度渐变（horizontal=true 随 x 变化，false 随 y 变化）。
  Image gradient({int w = 256, int h = 256, bool horizontal = true, int max = 255}) {
    final img = Image(width: w, height: h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final t = horizontal ? x / (w - 1) : y / (h - 1);
        final c = (t * max).round();
        img.setPixelRgb(x, y, c, c, c);
      }
    }
    return img;
  }

  Image flat({int w = 256, int h = 256, int c = 128}) {
    final img = Image(width: w, height: h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        img.setPixelRgb(x, y, c, c, c);
      }
    }
    return img;
  }

  test('同一图重复计算结果一致（确定性）', () {
    final img = gradient();
    expect(computePhash(img), computePhash(gradient()));
    expect(computePhash(img), computePhash(img));
  });

  test('整体亮度纯平移距离极小（能量丰富图 +30，仅 DC 变化）', () {
    // 白噪声图全部 64 个低频系数均有实质能量（频谱平坦），中位数稳定；
    // 值域 [0,200) 加 30 无舍入无截断 → DCT 线性平移仅改 DC，
    // 浮点求和顺序差异只造成个别压线 bit 翻转（容差 4）。
    // （斜坡/平坦图系数稀疏，中位数退化为噪声符号，见 computePhash 文档。）
    Image noise(int offset, int seed) {
      final rng = Random(seed);
      final img = Image(width: 256, height: 256);
      for (var y = 0; y < 256; y++) {
        for (var x = 0; x < 256; x++) {
          final c = rng.nextInt(200) + offset;
          img.setPixelRgb(x, y, c, c, c);
        }
      }
      return img;
    }

    expect(
      hammingDistance(computePhash(noise(0, 42)), computePhash(noise(30, 42))),
      lessThanOrEqualTo(4),
    );
  });

  test('平坦图：同图 hash 确定（零能量图为退化情形，见 computePhash 文档）', () {
    final a = flat(c: 128);
    expect(computePhash(a), computePhash(flat(c: 128)));
  });

  test('方向不同距离大（水平 vs 垂直渐变理论值 14）', () {
    final h = computePhash(gradient(horizontal: true));
    final v = computePhash(gradient(horizontal: false));
    expect(hammingDistance(h, v), greaterThan(10));
  });

  test('内容无关 → 距离大（渐变 vs 确定性伪随机噪声）', () {
    final rng = Random(42);
    final noise = Image(width: 256, height: 256);
    for (var y = 0; y < 256; y++) {
      for (var x = 0; x < 256; x++) {
        final c = rng.nextInt(256);
        noise.setPixelRgb(x, y, c, c, c);
      }
    }
    final n = computePhash(noise);
    expect(hammingDistance(n, computePhash(gradient())), greaterThan(20));
    expect(hammingDistance(n, computePhash(gradient(horizontal: false))),
        greaterThan(20));
  });

  test('JPEG 压缩容忍（quality 60 往返，平滑图低频几乎不变）', () {
    final g = gradient();
    final jpg = decodeJpg(encodeJpg(g, quality: 60))!;
    expect(
      hammingDistance(computePhash(g), computePhash(jpg)),
      // ponytail: image 4.9.2→4.12.0（Linux 迁移官方源重锁）实测 8，仍满足
      // 去重容忍（同图 ≤12 量级）；编码器再变时重校此值
      lessThanOrEqualTo(8),
    );
  });

  test('缩放重采样扰动有界（256→100 非整数倍，去重阈值内 ≤12）', () {
    final g = gradient();
    final resized = copyResize(g, width: 100, height: 100);
    expect(
      hammingDistance(computePhash(g), computePhash(resized)),
      lessThanOrEqualTo(12),
    );
  });
}

