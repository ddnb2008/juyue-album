import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:juyue_album/core/platform/video_keyframe_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VideoKeyframeClient', () {
    test('extractVideoKeyframes channel call with valid parameters', () async {
      // Mock MethodChannel
      const channel = MethodChannel('app/video_keyframes');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'extractVideoKeyframes') {
          expect(call.arguments, isA<Map>());
          final args = call.arguments as Map;
          expect(args['uri'], equals('content://video/1'));
          expect(args['maxK'], equals(8));
          // Return mock JPEG bytes
          return [Uint8List.fromList([255, 216, 255, 217])]; // JPEG magic numbers
        }
        return null;
      });

      try {
        final result = await VideoKeyframeClient.extractVideoKeyframes(
          uri: 'content://video/1',
          maxK: 8,
        );
        expect(result, isNotEmpty);
        expect(result.length, equals(1));
        expect(result[0], equals(Uint8List.fromList([255, 216, 255, 217])));
      } finally {
        // Clean up mock
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      }
    });

    test('extractVideoKeyframes returns empty list when channel returns null', () async {
      const channel = MethodChannel('app/video_keyframes');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        return null;
      });

      try {
        final result = await VideoKeyframeClient.extractVideoKeyframes(
          uri: 'content://video/empty',
          maxK: 8,
        );
        expect(result, isEmpty);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      }
    });

    test('extractVideoKeyframes with default maxK=8', () async {
      const channel = MethodChannel('app/video_keyframes');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        expect(args['maxK'], equals(8)); // Default value
        return [];
      });

      try {
        await VideoKeyframeClient.extractVideoKeyframes(
          uri: 'content://video/test',
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      }
    });
  });
}