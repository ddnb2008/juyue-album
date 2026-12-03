import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart';

/// 64bit pHash（细化 §0.1 / M5 去重用）。
///
/// 算法口径对齐 Python imagehash.phash（scipy dct norm='ortho'）：
/// 32×32 灰度（忽略宽高比，BT.601 luma）→ 2D DCT-II（ortho 归一化）→
/// 左上 8×8 低频系数（含 DC）→ 中位数阈值 → MSB-first 打包 64bit。
///
/// 性质：亮度整体偏移只改 DC 系数、中位数对单极值稳健 → hash 不变；
/// 微压缩/微缩放距离小；内容不同距离大。海明距离比较用
/// `core/utils/math_ext.dart` 的 [hammingDistance]。
///
/// 已知退化：系数稀疏的合成图（全平坦、纯斜坡等）中，多数 8×8 系数为
/// 浮点噪声零，中位数阈值退化为噪声符号比较 → hash 不稳定
/// （Python imagehash 同构行为）。真实照片频谱能量丰富，不触发此退化，
/// M5 去重不受影响。
int computePhash(Image image) {
  const n = 32;
  const low = 8;

  final small = (image.width == n && image.height == n)
      ? image
      : copyResize(image,
          width: n, height: n, interpolation: Interpolation.average);

  // 1. 灰度矩阵（BT.601）。
  final gray = Float64List(n * n);
  for (var y = 0; y < n; y++) {
    for (var x = 0; x < n; x++) {
      final p = small.getPixel(x, y);
      gray[y * n + x] = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
    }
  }

  // 2. 2D DCT-II：先对每行、再对每列做 1D DCT（可分离变换）。
  final rows = List.generate(n, (y) {
    final line = Float64List.sublistView(gray, y * n, y * n + n);
    return _dct1d(line);
  });
  final cols = List.generate(n, (x) {
    final col = Float64List(n);
    for (var y = 0; y < n; y++) {
      col[y] = rows[y][x];
    }
    return _dct1d(col);
  });

  // 3. 8×8 低频块 → 中位数阈值。
  final coeffs = Float64List(low * low);
  var ci = 0;
  for (var ky = 0; ky < low; ky++) {
    for (var kx = 0; kx < low; kx++) {
      coeffs[ci++] = cols[kx][ky];
    }
  }
  final sorted = coeffs.toList()..sort();
  final median = (sorted[31] + sorted[32]) / 2;

  // 4. MSB-first 打包。
  var hash = 0;
  var bit = 63;
  for (var i = 0; i < coeffs.length; i++) {
    if (coeffs[i] > median) {
      hash |= 1 << bit;
    }
    bit--;
  }
  return hash;
}

/// ---- 1D DCT-II（ortho 归一化，N=32 专用预计算表）----

const _n = 32;

/// cosTab[k * _n + i] = cos(π·(2i+1)·k / (2N))。
final Float64List _cosTab = _buildCosTab();
final Float64List _dctScale = _buildScale();

Float64List _buildCosTab() {
  final t = Float64List(_n * _n);
  for (var k = 0; k < _n; k++) {
    for (var i = 0; i < _n; i++) {
      t[k * _n + i] = math.cos(math.pi * (2 * i + 1) * k / (2 * _n));
    }
  }
  return t;
}

/// scipy ortho：k=0 → 2·√(1/4N)，k>0 → 2·√(1/2N)。
Float64List _buildScale() {
  final s = Float64List(_n);
  for (var k = 0; k < _n; k++) {
    s[k] = k == 0
        ? 2 * math.sqrt(1 / (4 * _n))
        : 2 * math.sqrt(1 / (2 * _n));
  }
  return s;
}

Float64List _dct1d(Float64List x) {
  final out = Float64List(x.length);
  for (var k = 0; k < x.length; k++) {
    var sum = 0.0;
    final base = k * _n;
    for (var i = 0; i < x.length; i++) {
      sum += x[i] * _cosTab[base + i];
    }
    out[k] = _dctScale[k] * sum;
  }
  return out;
}
