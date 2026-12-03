import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/data/face/local_face_client.dart';
import 'package:juyue_album/data/face/face_ort_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LocalFaceClient', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('local_face_test_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('init throws StateError when models missing', () async {
      final client = LocalFaceClient(baseDir: tempDir);
      expect(
        () => client.init(),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('models missing'),
        )),
      );
    });

    test('init throws StateError with specific missing file names', () async {
      final client = LocalFaceClient(baseDir: tempDir);
      try {
        await client.init();
        fail('should throw');
      } on StateError catch (e) {
        expect(e.message, contains('det_10g_fp16.onnx'));
        expect(e.message, contains('r50_fp16.onnx'));
      }
    });

    test('init succeeds when both models present', () async {
      // Create model directory and files.
      final modelDir = Directory('${tempDir.path}/models/egg2/face');
      await modelDir.create(recursive: true);
      final detFile = File('${modelDir.path}/det_10g_fp16.onnx');
      final recFile = File('${modelDir.path}/r50_fp16.onnx');
      await detFile.writeAsBytes([1, 2, 3]);
      await recFile.writeAsBytes([4, 5, 6]);

      // Mock the method channel to capture init call.
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('flutter_paddle_ocr/ort'),
        (call) async {
          calls.add(call);
          return null;
        },
      );

      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('flutter_paddle_ocr/ort'),
          null,
        );
      });

      final client = LocalFaceClient(baseDir: tempDir);
      await client.init();

      // Verify init was called with correct paths.
      expect(calls.length, 1);
      expect(calls[0].method, 'init');
      final args = calls[0].arguments as Map;
      expect(args['detModelPath'], detFile.path);
      expect(args['recModelPath'], recFile.path);

      client.dispose();
    });

    test('processPhoto throws if not initialized', () async {
      final client = LocalFaceClient(baseDir: tempDir);
      expect(
        () => client.processPhoto('/fake/image.jpg'),
        throwsA(isA<StateError>()),
      );
    });

    test('dispose is safe to call multiple times', () async {
      final client = LocalFaceClient(baseDir: tempDir);
      client.dispose();
      client.dispose();
      // No exception = pass.
    });
  });

  group('FaceOrtClient explicit paths', () {
    test('constructor accepts explicit model paths', () {
      final client = FaceOrtClient(
        detModelPath: '/fake/det.onnx',
        recModelPath: '/fake/rec.onnx',
      );
      // Constructor succeeds = pass (no runtime check needed).
      expect(client, isNotNull);
    });

    test('init with explicit paths skips rootBundle', () async {
      final client = FaceOrtClient(
        detModelPath: '/fake/det.onnx',
        recModelPath: '/fake/rec.onnx',
      );

      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('flutter_paddle_ocr/ort'),
        (call) async {
          calls.add(call);
          return null;
        },
      );

      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('flutter_paddle_ocr/ort'),
          null,
        );
      });

      await client.init();

      // Verify init was called with explicit paths (no rootBundle interaction).
      expect(calls.length, 1);
      expect(calls[0].method, 'init');
      final args = calls[0].arguments as Map;
      expect(args['detModelPath'], '/fake/det.onnx');
      expect(args['recModelPath'], '/fake/rec.onnx');

      client.dispose();
    });
  });
}
