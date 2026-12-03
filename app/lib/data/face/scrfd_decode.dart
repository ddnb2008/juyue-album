library;

import 'dart:typed_data';

/// SCRFD det_500m 解码（2026-10-18）：insightface scrfd.py 逐行移植。
///
/// 纯函数：输入=ORT 9 输出（Task 2 通道返回的扁平数组，顺序
/// scores_8/16/32, bbox_8/16/32, kps_8/16/32），输出=去重后人脸框
/// （坐标已除 detScale 回到**采样后位图空间**）。框到原图空间的
/// 映射由消费层 `FaceOrtClient.detect` 内 `mapBoxesToOriginalSpace` 完成；
/// kps 恒为采样空间（warp/对齐消费）。
/// fmc=3, strides=[8,16,32], num_anchors=2, use_kps=true（9 输出定版）。
class FaceBox {
  const FaceBox({
    required this.x1,
    required this.y1,
    required this.x2,
    required this.y2,
    required this.score,
    required this.kps,
  });
  final double x1, y1, x2, y2, score;

  /// 10 doubles：x0,y0..x4,y4（眼2鼻1嘴2）。
  final List<double> kps;
}

const List<int> kScrfdStrides = [8, 16, 32];
const int kScrfdNumAnchors = 2;

List<FaceBox> decodeScrfd(
  List<Float32List> outs, {
  required int inputSize,
  required double detScale,
  double detThresh = 0.5,
  double nmsThresh = 0.4,
}) {
  if (outs.length != 9) {
    throw FormatException('SCRFD expects 9 outputs, got ${outs.length}');
  }
  final candidates = <FaceBox>[];
  for (var level = 0; level < 3; level++) {
    final stride = kScrfdStrides[level];
    final scores = outs[level]; // (1,N,1) 扁平化 → 长度 N
    final bbox = outs[3 + level]; // 距离（未乘 stride）
    final kps = outs[6 + level];
    final grid = inputSize ~/ stride;
    final n = grid * grid * kScrfdNumAnchors;
    if (scores.length != n || bbox.length != n * 4 || kps.length != n * 10) {
      throw FormatException(
          'stride=$stride anchor count mismatch: scores=${scores.length} '
          '(expect $n), bbox=${bbox.length} (expect ${n * 4}), kps=${kps.length} (expect ${n * 10})');
    }
    for (var row = 0; row < grid; row++) {
      for (var col = 0; col < grid; col++) {
        for (var a = 0; a < kScrfdNumAnchors; a++) {
          final flat = (row * grid + col) * kScrfdNumAnchors + a;
          final s = scores[flat];
          if (s < detThresh) continue;
          // anchor center = (col·stride, row·stride)——scrfd.py mgrid 语义。
          final cx = col * stride.toDouble();
          final cy = row * stride.toDouble();
          final b = flat * 4;
          final x1 = cx - bbox[b] * stride;
          final y1 = cy - bbox[b + 1] * stride;
          final x2 = cx + bbox[b + 2] * stride;
          final y2 = cy + bbox[b + 3] * stride;
          if (x2 <= x1 || y2 <= y1) continue; // degenerate box guard (ponytail: cheap defense, sign fix is the real cure)
          final k = flat * 10;
          final kp = List<double>.generate(10, (i) {
            // distance2kps：偶位 x = cx+d，奇位 y = cy+d（全正号）。
            return (i.isEven ? cx : cy) + kps[k + i] * stride;
          });
          candidates.add(FaceBox(
              x1: x1 / detScale,
              y1: y1 / detScale,
              x2: x2 / detScale,
              y2: y2 / detScale,
              score: s.toDouble(),
              kps: [for (final v in kp) v / detScale]));
        }
      }
    }
  }
  // 按 score 降序（稳定）再 NMS——scrfd.py detect() 同序。
  final order = List<int>.generate(candidates.length, (i) => i);
  order.sort((a, b) => candidates[b].score.compareTo(candidates[a].score));
  final keep = <FaceBox>[];
  final suppressed = List<bool>.filled(candidates.length, false);
  for (var i = 0; i < order.length; i++) {
    final idx = order[i];
    if (suppressed[idx]) continue;
    keep.add(candidates[idx]);
    for (var j = i + 1; j < order.length; j++) {
      final jdx = order[j];
      if (suppressed[jdx]) continue;
      if (_iou(candidates[idx], candidates[jdx]) > nmsThresh) {
        suppressed[jdx] = true;
      }
    }
  }
  return keep;
}

double _iou(FaceBox a, FaceBox b) {
  final ix1 = a.x1 > b.x1 ? a.x1 : b.x1;
  final iy1 = a.y1 > b.y1 ? a.y1 : b.y1;
  final ix2 = a.x2 < b.x2 ? a.x2 : b.x2;
  final iy2 = a.y2 < b.y2 ? a.y2 : b.y2;
  final iw = ix2 - ix1, ih = iy2 - iy1;
  if (iw <= 0 || ih <= 0) return 0;
  final inter = iw * ih;
  final areaA = (a.x2 - a.x1) * (a.y2 - a.y1);
  final areaB = (b.x2 - b.x1) * (b.y2 - b.y1);
  return inter / (areaA + areaB - inter);
}
