// 人脸框采样空间→原图空间映射单元测试（2026-10-19）
// 验证 mapBoxesToOriginalSpace 纯函数：box 按轴缩放，kps 透传不变。

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/face/face_ort_client.dart';
import 'package:juyue_album/data/face/scrfd_decode.dart';

void main() {
  group('mapBoxesToOriginalSpace', () {
    test('uniform 2x scaling: box coords double, kps unchanged', () {
      // 输入：采样位图 1536×2048，原图 3072×4096（2x 均匀缩放）
      // box (806.0919, 1124.8109, 833.6609, 1159.0158)
      // 期望：(1612.1838, 2249.6218, 1667.3218, 2318.0316)
      final sampled = [
        FaceBox(
          x1: 806.0919,
          y1: 1124.8109,
          x2: 833.6609,
          y2: 1159.0158,
          score: 0.95,
          kps: [100.0, 200.0, 150.0, 250.0, 120.0, 300.0, 180.0, 350.0, 140.0, 400.0],
        ),
      ];

      final result = mapBoxesToOriginalSpace(
        sampled,
        sampledWidth: 1536,
        sampledHeight: 2048,
        origWidth: 3072,
        origHeight: 4096,
      );

      expect(result.length, 1);
      final b = result[0];
      // box 按轴缩放（2x）
      expect(b.x1, closeTo(1612.1838, 1e-3));
      expect(b.y1, closeTo(2249.6218, 1e-3));
      expect(b.x2, closeTo(1667.3218, 1e-3));
      expect(b.y2, closeTo(2318.0316, 1e-3));
      // score 不变
      expect(b.score, 0.95);
      // kps 透传不变（采样空间）
      expect(b.kps, [100.0, 200.0, 150.0, 250.0, 120.0, 300.0, 180.0, 350.0, 140.0, 400.0]);
    });

    test('non-uniform scaling: different X/Y factors', () {
      // 输入：采样位图 2000×1500，原图 4000×3000（X=2x, Y=2x）
      // box (100, 50, 300, 200)
      // 期望：(200, 100, 600, 400)
      final sampled = [
        FaceBox(
          x1: 100.0,
          y1: 50.0,
          x2: 300.0,
          y2: 200.0,
          score: 0.88,
          kps: [50.0, 60.0, 70.0, 80.0, 90.0, 100.0, 110.0, 120.0, 130.0, 140.0],
        ),
      ];

      final result = mapBoxesToOriginalSpace(
        sampled,
        sampledWidth: 2000,
        sampledHeight: 1500,
        origWidth: 4000,
        origHeight: 3000,
      );

      expect(result.length, 1);
      final b = result[0];
      // box 按轴缩放（X=2x, Y=2x）
      expect(b.x1, closeTo(200.0, 1e-3));
      expect(b.y1, closeTo(100.0, 1e-3));
      expect(b.x2, closeTo(600.0, 1e-3));
      expect(b.y2, closeTo(400.0, 1e-3));
      // score 不变
      expect(b.score, 0.88);
      // kps 透传不变
      expect(b.kps, [50.0, 60.0, 70.0, 80.0, 90.0, 100.0, 110.0, 120.0, 130.0, 140.0]);
    });

    test('non-uniform aspect: X=1.5x, Y=2x', () {
      // 输入：采样位图 1000×1000，原图 1500×2000（X=1.5x, Y=2x）
      // box (200, 300, 400, 500)
      // 期望：(300, 600, 600, 1000)
      final sampled = [
        FaceBox(
          x1: 200.0,
          y1: 300.0,
          x2: 400.0,
          y2: 500.0,
          score: 0.75,
          kps: [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0],
        ),
      ];

      final result = mapBoxesToOriginalSpace(
        sampled,
        sampledWidth: 1000,
        sampledHeight: 1000,
        origWidth: 1500,
        origHeight: 2000,
      );

      expect(result.length, 1);
      final b = result[0];
      // box 按轴缩放（X=1.5x, Y=2x）
      expect(b.x1, closeTo(300.0, 1e-3));
      expect(b.y1, closeTo(600.0, 1e-3));
      expect(b.x2, closeTo(600.0, 1e-3));
      expect(b.y2, closeTo(1000.0, 1e-3));
      // score 不变
      expect(b.score, 0.75);
      // kps 透传不变
      expect(b.kps, [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0]);
    });

    test('multiple boxes: all scaled independently', () {
      final sampled = [
        FaceBox(
          x1: 100.0,
          y1: 100.0,
          x2: 200.0,
          y2: 200.0,
          score: 0.9,
          kps: [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0],
        ),
        FaceBox(
          x1: 300.0,
          y1: 400.0,
          x2: 500.0,
          y2: 600.0,
          score: 0.85,
          kps: [15.0, 25.0, 35.0, 45.0, 55.0, 65.0, 75.0, 85.0, 95.0, 105.0],
        ),
      ];

      final result = mapBoxesToOriginalSpace(
        sampled,
        sampledWidth: 1000,
        sampledHeight: 1000,
        origWidth: 2000,
        origHeight: 2000,
      );

      expect(result.length, 2);
      // 第一个 box
      expect(result[0].x1, closeTo(200.0, 1e-3));
      expect(result[0].y1, closeTo(200.0, 1e-3));
      expect(result[0].x2, closeTo(400.0, 1e-3));
      expect(result[0].y2, closeTo(400.0, 1e-3));
      expect(result[0].score, 0.9);
      expect(result[0].kps, [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0]);
      // 第二个 box
      expect(result[1].x1, closeTo(600.0, 1e-3));
      expect(result[1].y1, closeTo(800.0, 1e-3));
      expect(result[1].x2, closeTo(1000.0, 1e-3));
      expect(result[1].y2, closeTo(1200.0, 1e-3));
      expect(result[1].score, 0.85);
      expect(result[1].kps, [15.0, 25.0, 35.0, 45.0, 55.0, 65.0, 75.0, 85.0, 95.0, 105.0]);
    });

    test('empty list: returns empty', () {
      final result = mapBoxesToOriginalSpace(
        [],
        sampledWidth: 1000,
        sampledHeight: 1000,
        origWidth: 2000,
        origHeight: 2000,
      );
      expect(result, isEmpty);
    });

    test('throws on invalid sampled dims', () {
      expect(
        () => mapBoxesToOriginalSpace(
          [FaceBox(x1: 0, y1: 0, x2: 1, y2: 1, score: 0.5, kps: List.filled(10, 0.0))],
          sampledWidth: 0,
          sampledHeight: 1000,
          origWidth: 2000,
          origHeight: 2000,
        ),
        throwsArgumentError,
      );
      expect(
        () => mapBoxesToOriginalSpace(
          [FaceBox(x1: 0, y1: 0, x2: 1, y2: 1, score: 0.5, kps: List.filled(10, 0.0))],
          sampledWidth: 1000,
          sampledHeight: -1,
          origWidth: 2000,
          origHeight: 2000,
        ),
        throwsArgumentError,
      );
    });
  });
}
