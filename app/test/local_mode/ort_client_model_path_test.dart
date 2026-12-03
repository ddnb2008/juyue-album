import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/features/local_mode/ort_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OrtClient modelPath parameter', () {
    test('uses device file path when modelPath provided (skips asset staging)',
        () async {
      // Create a fake model file
      final tempDir = await Directory.systemTemp.createTemp('ort_client_test');
      final modelFile = File('${tempDir.path}/test_model.onnx');
      await modelFile.writeAsString('fake model data');

      // Mock the method channel to capture createSession calls
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      final capturedPaths = <String>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createSession') {
          final modelPath = call.arguments['modelPath'] as String;
          capturedPaths.add(modelPath);
          return 1; // fake handle
        }
        if (call.method == 'run') {
          return <Object?, Object?>{}; // empty result
        }
        return null;
      });

      try {
        // Construct OrtClient with explicit modelPath
        final client = OrtClient(
          modelKey: 'test',
          modelPath: modelFile.path,
        );

        // Trigger session creation by running inference
        await client.run({
          'x': Float32List.fromList([1.0]),
        }, outputNames: ['y']);

        // Verify createSession was called with the device file path
        expect(capturedPaths.length, 1,
            reason: 'createSession should be called exactly once');
        expect(capturedPaths.first, modelFile.absolute.path,
            reason: 'Should use provided modelPath, not asset path');
        expect(capturedPaths.first, isNot(contains('assets/models/')),
            reason: 'Should not attempt asset staging when modelPath provided');
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await tempDir.delete(recursive: true);
      }
    });

    test('throws when modelPath file does not exist', () async {
      final tempDir = await Directory.systemTemp.createTemp('ort_client_test');
      final nonExistentPath = '${tempDir.path}/does_not_exist.onnx';

      // Mock the method channel
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        return null;
      });

      try {
        final client = OrtClient(
          modelKey: 'test',
          modelPath: nonExistentPath,
        );

        // Should throw StateError when trying to create session
        expect(
            () => client.run({
                  'x': Float32List.fromList([1.0]),
                }, outputNames: ['y']),
            throwsA(isA<StateError>()));
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await tempDir.delete(recursive: true);
      }
    });

    test('dtype passthrough: int64 dtype survives serialization', () async {
      // Create a fake model file
      final tempDir = await Directory.systemTemp.createTemp('ort_client_dtype_test');
      final modelFile = File('${tempDir.path}/test_model.onnx');
      await modelFile.writeAsString('fake model data');

      // Mock the method channel to capture run calls
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      Map<Object?, Object?>? capturedFeeds;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createSession') {
          return 1; // fake handle
        }
        if (call.method == 'run') {
          final args = call.arguments as Map<Object?, Object?>;
          capturedFeeds = args['feeds'] as Map<Object?, Object?>;
          return <Object?, Object?>{}; // empty result
        }
        return null;
      });

      try {
        final client = OrtClient(
          modelKey: 'test',
          modelPath: modelFile.path,
        );

        // Feed with explicit dtype=int64
        final feeds = <String, dynamic>{
          'x': {
            'data': Int64List.fromList([1, 2]),
            'shape': [1, 2],
            'dtype': 'int64',
          },
        };

        await client.run(feeds, outputNames: ['y']);

        // Verify dtype survived serialization
        expect(capturedFeeds, isNotNull);
        final xFeed = capturedFeeds!['x'] as Map<Object?, Object?>;
        expect(xFeed['dtype'], 'int64', reason: 'dtype must survive serialization');
        expect(xFeed['shape'], [1, 2]);
        expect(xFeed['data'], [1, 2]);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await tempDir.delete(recursive: true);
      }
    });

    test('dtype passthrough: no dtype key when not provided (backward compat)', () async {
      // Create a fake model file
      final tempDir = await Directory.systemTemp.createTemp('ort_client_no_dtype_test');
      final modelFile = File('${tempDir.path}/test_model.onnx');
      await modelFile.writeAsString('fake model data');

      // Mock the method channel to capture run calls
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      Map<Object?, Object?>? capturedFeeds;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createSession') {
          return 1; // fake handle
        }
        if (call.method == 'run') {
          final args = call.arguments as Map<Object?, Object?>;
          capturedFeeds = args['feeds'] as Map<Object?, Object?>;
          return <Object?, Object?>{}; // empty result
        }
        return null;
      });

      try {
        final client = OrtClient(
          modelKey: 'test',
          modelPath: modelFile.path,
        );

        // Feed WITHOUT dtype (backward compat)
        final feeds = <String, dynamic>{
          'x': {
            'data': Float32List.fromList([1.0, 2.0]),
            'shape': [1, 2],
          },
        };

        await client.run(feeds, outputNames: ['y']);

        // Verify NO dtype key when not provided
        expect(capturedFeeds, isNotNull);
        final xFeed = capturedFeeds!['x'] as Map<Object?, Object?>;
        expect(xFeed.containsKey('dtype'), isFalse,
            reason: 'dtype key must be omitted when not provided (backward compat)');
        expect(xFeed['shape'], [1, 2]);
        expect(xFeed['data'], [1.0, 2.0]);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await tempDir.delete(recursive: true);
      }
    });

  });
}
