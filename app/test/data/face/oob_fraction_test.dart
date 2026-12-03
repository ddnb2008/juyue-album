library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/face/face_align.dart';

void main() {
  group('oobFractionForKps 合成 kps', () {
    test('中心脸 → fraction ≈ 0', () {
      // 5 点分布在 1024×1024 中心区域，对齐窗完全在界内
      final kps = [
        500.0, 490.0, // 左眼
        530.0, 490.0, // 右眼
        515.0, 510.0, // 鼻尖
        505.0, 530.0, // 左嘴角
        525.0, 530.0, // 右嘴角
      ];
      final frac = oobFractionForKps(kps, sampledWidth: 1024, sampledHeight: 1024);
      expect(frac, closeTo(0.0, 0.01));
    });

    test('kps 远在界外 → fraction ≈ 1', () {
      // 5 点全在 (-500, -500) 附近，远离采样空间 → 逆映射全出界
      final kps = [
        -500.0, -510.0,
        -490.0, -510.0,
        -495.0, -490.0,
        -505.0, -480.0,
        -485.0, -480.0,
      ];
      final frac = oobFractionForKps(kps, sampledWidth: 1024, sampledHeight: 1024);
      expect(frac, greaterThan(0.95));
    });

    test('kps 在左上角 → 部分出界', () {
      // 5 点紧靠 (5,5)，对齐窗大部分出左上界
      final kps = [
        5.0, 10.0,
        15.0, 10.0,
        10.0, 15.0,
        5.0, 20.0,
        15.0, 20.0,
      ];
      final frac = oobFractionForKps(kps, sampledWidth: 1024, sampledHeight: 1024);
      expect(frac, greaterThan(0.0));
      expect(frac, lessThan(1.0));
    });
  });

  group('oobFractionForKps 真机 fixture', () {
    test('17 张脸 alignMatrix 与独立参考吻合（±1e-6）', () {
      final file = File('test/data/face/fixtures/align-corrected.json');
      final json = jsonDecode(file.readAsStringSync()) as List;
      for (final entry in json) {
        final e = entry as Map<String, dynamic>;
        final kps = (e['kps'] as List).cast<double>();
        final expectedMatrix = (e['alignMatrix'] as List).cast<double>();
        final computedMatrix = alignMatrixForKps(kps);
        for (var i = 0; i < 6; i++) {
          expect(computedMatrix[i], closeTo(expectedMatrix[i], 1e-6),
              reason: '${e['faceId']} matrix[$i]: expected=${expectedMatrix[i]} got=${computedMatrix[i]}');
        }
      }
    });

    test('17 张脸 oobFraction 与离线基准吻合（±0.02）', () {
      final file = File('test/data/face/fixtures/align-corrected.json');
      final json = jsonDecode(file.readAsStringSync()) as List;
      for (final entry in json) {
        final e = entry as Map<String, dynamic>;
        final kps = (e['kps'] as List).cast<double>();
        final w = e['sampledW'] as int;
        final h = e['sampledH'] as int;
        final expected = (e['oobFraction'] as num).toDouble();
        final computed = oobFractionForKps(kps, sampledWidth: w, sampledHeight: h);
        expect(computed, closeTo(expected, 0.02),
            reason: '${e['faceId']}: expected=$expected got=$computed');
      }
    });

    test('几何不变量：修正矩阵把 kps 质心映到模板质心', () {
      final file = File('test/data/face/fixtures/align-corrected.json');
      final json = jsonDecode(file.readAsStringSync()) as List;
      // 模板质心（kArcTemplate5 五点均值）
      const templateCx = (38.2946 + 73.5318 + 56.0252 + 41.5493 + 70.7299) / 5;
      const templateCy = (51.6963 + 51.5014 + 71.7366 + 92.3655 + 92.2041) / 5;
      for (final entry in json) {
        final e = entry as Map<String, dynamic>;
        final kps = (e['kps'] as List).cast<double>();
        final matrix = alignMatrixForKps(kps);
        // kps 质心
        var kpsCx = 0.0, kpsCy = 0.0;
        for (var i = 0; i < 5; i++) {
          kpsCx += kps[2 * i];
          kpsCy += kps[2 * i + 1];
        }
        kpsCx /= 5;
        kpsCy /= 5;
        // 应用矩阵：存储格式 [a, -b, tx, b, a, ty]
        // 正向变换 xd = a·xs + (-b)·ys + tx = m[0]·xs + m[1]·ys + m[2]
        final xd = matrix[0] * kpsCx + matrix[1] * kpsCy + matrix[2];
        final yd = matrix[3] * kpsCx + matrix[4] * kpsCy + matrix[5];
        expect(xd, closeTo(templateCx, 1e-3),
            reason: '${e['faceId']} x: expected=$templateCx got=$xd');
        expect(yd, closeTo(templateCy, 1e-3),
            reason: '${e['faceId']} y: expected=$templateCy got=$yd');
      }
    });
  });
}
