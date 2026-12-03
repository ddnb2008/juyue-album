/// ArcFace 5 点对齐（2026-10-18）：Umeyama 相似变换闭式解。
///
/// 等价 skimage SimilarityTransform.estimate(src, dst)（无反射、含缩放），
/// 但走闭式最小二乘（无 SVD）。M 前向映射 src→dst；Kotlin 端按 M⁻¹
/// 逆采样（cv2.warpAffine 语义，borderValue=0）。
library;

/// arcface_dst（face_align.py 原样，image_size=112 → ratio=1, diff_x=0）。
const List<double> kArcTemplate5 = [
  38.2946, 51.6963, //
  73.5318, 51.5014, //
  56.0252, 71.7366, //
  41.5493, 92.3655, //
  70.7299, 92.2041, //
];

/// 闭式相似最小二乘：xd = a·xs − b·ys + tx；yd = b·xs + a·ys + ty。
/// 返回 [a, -b, tx, b, a, ty]（2×3 行主序，(0,1) 槽为 −b，2026-10-19 符号修复）。
List<double> umeyamaSimilarity(List<double> src, List<double> dst) {
  assert(src.length == 10 && dst.length == 10);
  var mx = 0.0, my = 0.0, dx = 0.0, dy = 0.0;
  for (var i = 0; i < 5; i++) {
    mx += src[2 * i];
    my += src[2 * i + 1];
    dx += dst[2 * i];
    dy += dst[2 * i + 1];
  }
  mx /= 5;
  my /= 5;
  dx /= 5;
  dy /= 5;
  var numA = 0.0, numB = 0.0, den = 0.0;
  for (var i = 0; i < 5; i++) {
    final sx = src[2 * i] - mx, sy = src[2 * i + 1] - my;
    final ex = dst[2 * i] - dx, ey = dst[2 * i + 1] - dy;
    numA += ex * sx + ey * sy; // a 分子
    numB += ey * sx - ex * sy; // b 分子（Umeyama 闭式：b = Σ(ey·sx - ex·sy) / den）
    den += sx * sx + sy * sy;
  }
  final a = numA / den, b = numB / den;
  return [a, -b, dx - a * mx + b * my, b, a, dy - b * mx - a * my];
}

/// 检测 kps（10 doubles）→ 对齐矩阵（src=kps, dst=模板）。
List<double> alignMatrixForKps(List<double> kps) =>
    umeyamaSimilarity(kps, kArcTemplate5);

/// 2×3 仿射矩阵求逆（行主序 [a,b,tx,c,d,ty]）。
/// 矩阵形式 [[a,b,tx],[c,d,ty]]，逆矩阵 det=ad-bc，det=0 或含 NaN/Inf 返回 null。
List<double>? invert2x3(List<double> m) {
  assert(m.length == 6);
  final a = m[0], b = m[1], tx = m[2], c = m[3], d = m[4], ty = m[5];
  // 检查输入是否含 NaN/Inf（Umeyama 退化时会产生）
  if (a.isNaN || a.isInfinite || b.isNaN || b.isInfinite ||
      c.isNaN || c.isInfinite || d.isNaN || d.isInfinite) {
    return null;
  }
  final det = a * d - b * c;
  if (det.abs() < 1e-12) return null;
  final invDet = 1.0 / det;
  return [
    d * invDet,
    -b * invDet,
    (-d * tx + b * ty) * invDet,
    -c * invDet,
    a * invDet,
    (c * tx - a * ty) * invDet,
  ];
}

/// 输入=采样空间 kps（10 doubles）；输出=对齐窗出界占比（0..1）。
/// 计算逆矩阵后采样 112×112 全网格，统计逆映射回采样空间后落在
/// [0, w-1]×[0, h-1] 之外的占比。>阈值判垃圾脸（黑图）。
double oobFractionForKps(
  List<double> kps, {
  required int sampledWidth,
  required int sampledHeight,
}) {
  final matrix = alignMatrixForKps(kps);
  final inv = invert2x3(matrix);
  if (inv == null) return 1.0; // 奇异矩阵=全出界
  const size = 112;
  var oob = 0;
  final total = size * size;
  final wMax = sampledWidth - 1.0;
  final hMax = sampledHeight - 1.0;
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      final sx = inv[0] * x + inv[1] * y + inv[2];
      final sy = inv[3] * x + inv[4] * y + inv[5];
      if (sx < 0 || sx > wMax || sy < 0 || sy > hMax) oob++;
    }
  }
  return oob / total;
}
