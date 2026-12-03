/// 共享图像哈希 / 清晰度工具（M5 去重与 B9 事前合并层共用）。
///
/// 从 dedup_service 抽出（2026-09-04），口径不变：
/// - dHash：8x9 灰度行内右>左梯度位 64bit（P0 dedup_scan 同款）；
/// - lapVar：512 灰度 3x3 拉普拉斯核方差（清晰度代理，越大越锐）。
/// 两处消费方阈值不同（M5 删除口径 dHash≤4 / 合并层省调用口径
/// dHash≤8），阈值在各自调用方，本文件只提供纯计算。
///
/// 清晰度有两条解码路径，方差公式是同一个（[laplacianVariance]）：
/// - [lapVarOfThumb]：image 包纯 Dart 解码到 512x512，同步，不需要 dart:ui，
///   可在后台 isolate 里跑（事前合并层 stage2 等同步调用方仍用）；
/// - [lapVarOfBytes]：引擎原生解码到 128x128，异步，只能在主 isolate 调用；
///   查重首扫 2026-12-01 起走这条（纯 Dart 解码曾是首扫最慢的一段）。
///   两个口径的数值不可互比，只在同一组内做相对比较（keep = 最大）。
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// 从已解码图像计算 dHash（纯函数；无需 IO，preprocessor 与 isolate 共用）。
int? computeDhash(img.Image image) {
  try {
    final g = img.copyResize(image, width: 9, height: 8);
    var bits = 0;
    for (var y = 0; y < 8; y++) {
      for (var x = 0; x < 8; x++) {
        final l = _luma(g.getPixel(x, y));
        final r = _luma(g.getPixel(x + 1, y));
        bits = (bits << 1) | (r > l ? 1 : 0);
      }
    }
    return bits;
  } catch (_) {
    return null;
  }
}

/// 解码缩略图文件并计算 dHash（文件缺失/解码失败 → null）。
int? dhashOfThumb(String thumbPath) {
  final f = File(thumbPath);
  if (!f.existsSync()) return null;
  try {
    final im = img.decodeImage(f.readAsBytesSync());
    if (im == null) return null;
    return computeDhash(im);
  } catch (_) {
    return null;
  }
}

/// 拉普拉斯方差（P0 口径：灰度网格内点的 3x3 拉普拉斯核方差，越大越锐）。
/// 纯函数，网格边长不限（512 与 128 两个口径共用）。
double laplacianVariance(List<List<double>> a) {
  var sum = 0.0;
  var sum2 = 0.0;
  var cnt = 0;
  for (var y = 1; y < a.length - 1; y++) {
    for (var x = 1; x < a[y].length - 1; x++) {
      final lap =
          -4 * a[y][x] + a[y - 1][x] + a[y + 1][x] + a[y][x - 1] + a[y][x + 1];
      sum += lap;
      sum2 += lap * lap;
      cnt++;
    }
  }
  final mean = sum / cnt;
  return sum2 / cnt - mean * mean;
}

/// 拉普拉斯方差（512 口径）：image 包纯 Dart 解码缩略图文件并拉伸到 512x512。
/// 文件缺失/解码失败 → 0（与 M5 原实现一致：无证据不参与择优竞争）。
double lapVarOfThumb(String? thumbPath) {
  if (thumbPath == null) return 0;
  final f = File(thumbPath);
  if (!f.existsSync()) return 0;
  try {
    final im = img.decodeImage(f.readAsBytesSync());
    if (im == null) return 0;
    final g = img.copyResize(im, width: 512, height: 512);
    final a = List.generate(
        512,
        (y) => List.generate(512, (x) {
              final p = g.getPixel(x, y);
              return 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
            }));
    return laplacianVariance(a);
  } catch (_) {
    return 0;
  }
}

/// 拉普拉斯方差（128 口径）：[bytes] 交给引擎原生解码（dart:ui，异步）到
/// 128x128——与 512 口径同样不保长宽比；灰度取 RGBA 字节的通道值
/// （0.299 r + 0.587 g + 0.114 b），再走 [laplacianVariance]。只能在主 isolate
/// 调用（要 dart:ui）。解码失败 → 0（与 [lapVarOfThumb] 同口径）。
Future<double> lapVarOfBytes(Uint8List bytes) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(bytes,
        targetWidth: 128, targetHeight: 128);
    image = (await codec.getNextFrame()).image;
    // 默认 rawRgba：8 位/通道、行主序。
    final data = await image.toByteData();
    if (data == null) return 0;
    final w = image.width;
    final h = image.height;
    if (w < 3 || h < 3) return 0; // 没有内点，方差无定义
    final rgba =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final a = List.generate(
        h,
        (y) => List.generate(w, (x) {
              final i = (y * w + x) * 4;
              return 0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2];
            }));
    return laplacianVariance(a);
  } catch (_) {
    return 0;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

double _luma(img.Pixel p) => 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
