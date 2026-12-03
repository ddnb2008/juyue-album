library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/face/scrfd_decode.dart';

/// 合成输出构造：640 输入，stride=8 层在 anchor (row=r,col=c,a=0) 处埋一张
/// 已解码距离的人脸（分数 0.9），其余全 0。期望 decode 后 bbox 中心 =
/// 该 anchor 中心，kps = 中心 + kps 距离。
void main() {
  const size = 640;
  // stride 8: h=w=80, numAnchors=2 → N=12800; stride16: 3200; stride32: 800.
  const n8 = 80 * 80 * 2, n16 = 40 * 40 * 2, n32 = 20 * 20 * 2;
  test('埋点 anchor 解码出正确 bbox/kps（detScale=1）', () {
    // anchor (row=10, col=20, a=0) at stride 8 → flat idx =
    // (10*80 + 20)*2 + 0 = 1620. 中心 = (160, 80).
    const flat = (10 * 80 + 20) * 2 + 0;
    final scores8 = Float32List(n8);
    final bbox8 = Float32List(n8 * 4);
    final kps8 = Float32List(n8 * 10);
    scores8[flat] = 0.9;
    // distances AFTER ×stride (decode 不再乘——本函数负责乘 stride)。
    // 构造「原始输出」= 期望距离/8，decode 内乘回 8。
    // 修正后公式：x1 = cx - l*stride, y1 = cy - t*stride
    bbox8[flat * 4 + 0] = 10 / 8; // l (positive for left of center)
    bbox8[flat * 4 + 1] = 12 / 8; // t (positive for above center)
    bbox8[flat * 4 + 2] = 10 / 8; // r
    bbox8[flat * 4 + 3] = 12 / 8; // b
    for (var k = 0; k < 10; k++) {
      kps8[flat * 10 + k] = (k + 1) / 8;
    }
    final outs = [
      scores8, Float32List(n16), Float32List(n32),
      bbox8, Float32List(n16 * 4), Float32List(n32 * 4),
      kps8, Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 1.0);
    expect(faces.length, 1);
    final f = faces.first;
    expect(f.score, closeTo(0.9, 1e-6));
    expect(f.x1, closeTo(160 - 10, 1e-3));
    expect(f.y1, closeTo(80 - 12, 1e-3));
    expect(f.x2, closeTo(160 + 10, 1e-3));
    expect(f.y2, closeTo(80 + 12, 1e-3));
    // kps[0] = (160+1, 80+2)
    expect(f.kps[0], closeTo(161, 1e-3));
    expect(f.kps[1], closeTo(82, 1e-3));
    expect(f.kps[8], closeTo(169, 1e-3));
    expect(f.kps[9], closeTo(90, 1e-3));
  });

  test('detScale≠1 时坐标缩放回原图空间', () {
    const flat = (0 * 80 + 0) * 2 + 0; // anchor (0,0,a=0)
    final scores8 = Float32List(n8);
    final bbox8 = Float32List(n8 * 4);
    scores8[flat] = 0.99;
    bbox8[flat * 4 + 0] = 5 / 8; // l (positive)
    bbox8[flat * 4 + 1] = 5 / 8; // t (positive)
    bbox8[flat * 4 + 2] = 5 / 8; // r
    bbox8[flat * 4 + 3] = 5 / 8; // b
    final outs = [
      scores8, Float32List(n16), Float32List(n32),
      bbox8, Float32List(n16 * 4), Float32List(n32 * 4),
      Float32List(n8 * 10), Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 0.5);
    expect(faces.single.x2, closeTo(10, 1e-3)); // 5 / 0.5
  });

  test('NMS 去重叠：同位双 anchor 只留一张', () {
    const f0 = (3 * 80 + 3) * 2 + 0;
    const f1 = f0 + 1; // 同anchor 中心的第二个 anchor
    final scores8 = Float32List(n8);
    final bbox8 = Float32List(n8 * 4);
    scores8[f0] = 0.9;
    scores8[f1] = 0.8;
    for (final i in [f0, f1]) {
      bbox8[i * 4 + 0] = 8 / 8; // l (positive)
      bbox8[i * 4 + 1] = 8 / 8; // t (positive)
      bbox8[i * 4 + 2] = 8 / 8; // r
      bbox8[i * 4 + 3] = 8 / 8; // b
    }
    final outs = [
      scores8, Float32List(n16), Float32List(n32),
      bbox8, Float32List(n16 * 4), Float32List(n32 * 4),
      Float32List(n8 * 10), Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 1.0);
    expect(faces.length, 1);
    expect(faces.single.score, closeTo(0.9, 1e-6));
  });

  test('输出数≠9 抛 FormatError', () {
    expect(
      () => decodeScrfd(List.filled(8, Float32List(1)), inputSize: 640, detScale: 1.0),
      throwsA(isA<FormatException>()),
    );
  });

  test('Case A: 非对称距离（stride=8, col=10, row=10）', () {
    // cx=80, cy=80, bbox=[5,6,3,4] → x1=40, y1=32, x2=104, y2=112
    const flat = (10 * 80 + 10) * 2 + 0;
    final scores8 = Float32List(n8);
    final bbox8 = Float32List(n8 * 4);
    scores8[flat] = 0.9;
    bbox8[flat * 4 + 0] = 5; // l
    bbox8[flat * 4 + 1] = 6; // t
    bbox8[flat * 4 + 2] = 3; // r
    bbox8[flat * 4 + 3] = 4; // b
    final outs = [
      scores8, Float32List(n16), Float32List(n32),
      bbox8, Float32List(n16 * 4), Float32List(n32 * 4),
      Float32List(n8 * 10), Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 1.0);
    expect(faces.length, 1);
    expect(faces.single.x1, closeTo(40, 1e-3));
    expect(faces.single.y1, closeTo(32, 1e-3));
    expect(faces.single.x2, closeTo(104, 1e-3));
    expect(faces.single.y2, closeTo(112, 1e-3));
  });

  test('Case B: 对称距离（stride=16, col=5, row=20）', () {
    // cx=80, cy=320, bbox=[4,4,4,4] → x1=16, y1=256, x2=144, y2=384
    final stride = 16;
    final grid = size ~/ stride; // 40
    final flat = (20 * grid + 5) * 2 + 0;
    final scores16 = Float32List(n16);
    final bbox16 = Float32List(n16 * 4);
    scores16[flat] = 0.9;
    bbox16[flat * 4 + 0] = 4; // l
    bbox16[flat * 4 + 1] = 4; // t
    bbox16[flat * 4 + 2] = 4; // r
    bbox16[flat * 4 + 3] = 4; // b
    final outs = [
      Float32List(n8), scores16, Float32List(n32),
      Float32List(n8 * 4), bbox16, Float32List(n32 * 4),
      Float32List(n8 * 10), Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 1.0);
    expect(faces.length, 1);
    expect(faces.single.x1, closeTo(16, 1e-3));
    expect(faces.single.y1, closeTo(256, 1e-3));
    expect(faces.single.x2, closeTo(144, 1e-3));
    expect(faces.single.y2, closeTo(384, 1e-3));
  });

  test('Case C: 退化框守卫（负距离导致框反转）', () {
    // bbox=[-5,5,1,1] stride=8 → x1=80-(-5)*8=120, x2=80+1*8=88 → x2<x1, should skip
    const flat = (10 * 80 + 10) * 2 + 0;
    final scores8 = Float32List(n8);
    final bbox8 = Float32List(n8 * 4);
    scores8[flat] = 0.9;
    bbox8[flat * 4 + 0] = -5; // l (negative → x1 > cx)
    bbox8[flat * 4 + 1] = 5; // t
    bbox8[flat * 4 + 2] = 1; // r
    bbox8[flat * 4 + 3] = 1; // b
    final outs = [
      scores8, Float32List(n16), Float32List(n32),
      bbox8, Float32List(n16 * 4), Float32List(n32 * 4),
      Float32List(n8 * 10), Float32List(n16 * 10), Float32List(n32 * 10),
    ];
    final faces = decodeScrfd(outs, inputSize: size, detScale: 1.0);
    expect(faces.length, 0); // degenerate box skipped
  });
}
