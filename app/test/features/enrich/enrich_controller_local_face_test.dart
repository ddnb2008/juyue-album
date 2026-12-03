import 'dart:convert';
import 'dart:typed_data';

import 'package:juyue_album/data/face/face_ort_client.dart';
import 'package:juyue_album/data/face/local_face_client.dart';
import 'package:juyue_album/data/face/photo_face_convert.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Task 2: local face lane wiring tests (red-first, will fail until wired)
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('photoFacesToEnrichFaces pure conversion', () {
    test('T2.1: bbox直传 + cropB64=base64', () {
      final photoFace = PhotoFace(
        bbox: [10.0, 20.0, 100.0, 200.0],
        score: 0.95,
        vec: Float32List.fromList(List.filled(512, 0.1)),
        alignedJpeg: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]), // fake JPEG
        eyeRatio: 0.3,
      );
      final result = PhotoFacesResult([photoFace]);

      final enrichFaces = photoFacesToEnrichFaces(result);

      expect(enrichFaces.length, 1);
      final ef = enrichFaces.first;
      // bbox 直传（原图空间）
      expect(ef.bboxMid, [10.0, 20.0, 100.0, 200.0]);
      expect(ef.score, 0.95);
      // vec 转 List<double>
      expect(ef.vec.length, 512);
      expect(ef.vec.first, closeTo(0.1, 1e-6));
      // cropB64 = base64Encode(alignedJpeg)
      expect(ef.cropB64, base64Encode([0xFF, 0xD8, 0xFF, 0xE0]));
      expect(ef.eyeRatio, 0.3);
    });

    test('T2.2: 空脸列表→空输出', () {
      final result = PhotoFacesResult([]);
      final enrichFaces = photoFacesToEnrichFaces(result);
      expect(enrichFaces, isEmpty);
    });
  });

  group('U8 本地人脸客户端 dispose 面（m5 残留）', () {
    test('container.dispose() 释放 _localFaceClient（此前 onDispose 只关云客户端）', () {
      final spy = _SpyFaceClient();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(enrichControllerProvider.notifier).debugLocalFaceClient = spy;
      expect(spy.disposed, isFalse, reason: '前置：注入后未销毁容器不得触发释放');
      container.dispose();
      expect(spy.disposed, isTrue,
          reason: 'onDispose 必须释放本地人脸客户端（ORT session 不随进程常驻）');
    });
  });
}

/// 记录 dispose 调用的假件（不触真模型路径，只验释放契约）。
class _SpyFaceClient extends LocalFaceClient {
  bool disposed = false;

  @override
  void dispose() => disposed = true;
}
