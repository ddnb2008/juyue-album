library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/face/face_align.dart';

void main() {
  test('恒等：src==dst → 单位矩阵', () {
    final m = umeyamaSimilarity(kArcTemplate5, kArcTemplate5);
    expect(m[0], closeTo(1, 1e-9));
    expect(m[1], closeTo(0, 1e-9));
    expect(m[2], closeTo(0, 1e-9));
    expect(m[3], closeTo(0, 1e-9));
    expect(m[4], closeTo(1, 1e-9));
    expect(m[5], closeTo(0, 1e-9));
  });

  test('纯平移：dst = src + (5, 7)', () {
    final src = kArcTemplate5;
    final dst = <double>[
      for (var i = 0; i < 10; i++) src[i] + (i.isEven ? 5.0 : 7.0),
    ];
    final m = umeyamaSimilarity(src, dst);
    expect(m[0], closeTo(1, 1e-9));
    expect(m[1], closeTo(0, 1e-9));
    expect(m[2], closeTo(5, 1e-9));
    expect(m[5], closeTo(7, 1e-9));
  });

  test('缩放+旋转 90°：dst = 2·R90·src', () {
    final src = <double>[10, 20, 30, 25, 22, 40, 15, 45, 35, 42];
    final dst = <double>[
      for (var i = 0; i < 5; i++) ...[-2 * src[2 * i + 1], 2 * src[2 * i]],
    ];
    final m = umeyamaSimilarity(src, dst);
    // a=0, b=2 → storage [a, -b, tx, b, a, ty] = [0, -2, 0, 2, 0, 0]
    expect(m[0], closeTo(0, 1e-9));
    expect(m[1], closeTo(-2, 1e-9));
    expect(m[3], closeTo(2, 1e-9));
    expect(m[4], closeTo(0, 1e-9));
    expect(m[2], closeTo(0, 1e-6));
    expect(m[5], closeTo(0, 1e-6));
  });

  test('alignMatrixForKps 把检测 kps 映到模板附近', () {
    final a = 1.3, b = -0.4, tx = 8.0, ty = -3.0;
    final kps = <double>[
      for (var i = 0; i < 5; i++) ...[
        a * kArcTemplate5[2 * i] - b * kArcTemplate5[2 * i + 1] + tx,
        b * kArcTemplate5[2 * i] + a * kArcTemplate5[2 * i + 1] + ty,
      ],
    ];
    final m = alignMatrixForKps(kps);
    for (var i = 0; i < 5; i++) {
      // 存储格式 [a, -b, tx, b, a, ty]，正向变换 xd = m[0]*xs + m[1]*ys + m[2]
      final xd = m[0] * kps[2 * i] + m[1] * kps[2 * i + 1] + m[2];
      final yd = m[3] * kps[2 * i] + m[4] * kps[2 * i + 1] + m[5];
      expect(xd, closeTo(kArcTemplate5[2 * i], 1e-6));
      expect(yd, closeTo(kArcTemplate5[2 * i + 1], 1e-6));
    }
  });
}
