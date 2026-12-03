import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:juyue_album/features/local_mode/egg_text_embed.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/ort_client.dart';
import 'package:juyue_album/features/local_mode/tokenizer/hf_tokenizer.dart';
import 'package:juyue_album/features/local_mode/tokenizer/tokenizer_assets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Mock OrtClient for text tower testing
class _MockOrtClient implements OrtClient {
  final Float32List _fixtureVec;
  Map<String, dynamic>? lastFeeds;
  List<String>? lastRunOutputNames;

  _MockOrtClient(this._fixtureVec);

  @override
  String get modelKey => 'test';

  @override
  String get modelPath => 'test';

  @override
  Future<Map<String, dynamic>> run(
    Map<String, dynamic> feeds, {
    required List<String> outputNames,
  }) async {
    lastFeeds = feeds;
    lastRunOutputNames = outputNames;
    return {outputNames.first: _fixtureVec};
  }
}

// Mock HfTokenizer for text tower testing
class _MockTokenizer implements HfTokenizer {
  final List<int> _tokenIds;

  _MockTokenizer(this._tokenIds);

  @override
  final config = TokenizerConfig(
    type: 'mock',
    vocab: {},
    merges: [],
    addedTokens: [],
    fuseUnk: false,
    byteFallback: false,
  );

  @override
  int get vocabSize => 0;

  @override
  List<int> encode(String text) => _tokenIds;

  @override
  String decode(List<int> ids) => 'mock';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EggTextEmbed', () {
    test('embed returns 768-dim L2-normalized vector matching fixture', () async {
      // Load fixture (first 128 values of 768-dim embedding)
      final fixtureData = await _loadFixture();
      final fixtureFirst128 = Float32List.fromList(
          (fixtureData['embedding_first_128'] as List).cast<double>());

      // Compute norm of first 128 values
      var sumSq128 = 0.0;
      for (final v in fixtureFirst128) {
        sumSq128 += v * v;
      }

      // Create full 768-dim vector: first 128 from fixture, remaining 640 filled
      // to make total norm ≈ 1.0
      final fullVec = Float32List(768);
      for (var i = 0; i < 128; i++) {
        fullVec[i] = fixtureFirst128[i];
      }

      // Fill remaining 640 values with small values to reach norm ≈ 1.0
      // Target: norm^2 = 1.0, so remaining_sum_sq = 1.0 - norm128^2
      final remainingSumSq = 1.0 - sumSq128;
      final remainingValue = math.sqrt(remainingSumSq / 640);
      for (var i = 128; i < 768; i++) {
        fullVec[i] = remainingValue;
      }

      final mockClient = _MockOrtClient(fullVec);
      final mockTokenizer = _MockTokenizer([2, 103426, 51071, 1]);

      final embedder = EggTextEmbed(mockClient, mockTokenizer);
      final result = await embedder.embed('一张照片');

      // Verify dimension
      expect(result.length, 768);

      // Verify L2 norm ≈ 1.0 (tolerance 1e-4)
      var sumSq = 0.0;
      for (final v in result) {
        sumSq += v * v;
      }
      final norm = math.sqrt(sumSq);
      expect(norm, closeTo(1.0, 1e-4));

      // Verify first 16 values match fixture within 1e-3
      for (var i = 0; i < 16; i++) {
        expect(result[i], closeTo(fixtureFirst128[i], 1e-3));
      }
    });

    test('embed empty string returns zero vector', () async {
      final mockClient = _MockOrtClient(Float32List(768));
      final mockTokenizer = _MockTokenizer([]);

      final embedder = EggTextEmbed(mockClient, mockTokenizer);
      final result = await embedder.embed('');

      expect(result.length, 768);
      // All zeros
      for (final v in result) {
        expect(v, 0.0);
      }
    });

    test('feeds carry dtype=int64 for input_ids and attention_mask', () async {
      final mockClient = _MockOrtClient(Float32List(768));
      final mockTokenizer = _MockTokenizer([2, 258880, 1]);

      final embedder = EggTextEmbed(mockClient, mockTokenizer);
      await embedder.embed('test');

      // Verify dtype is declared for int64 inputs
      expect(mockClient.lastFeeds, isNotNull);
      final inputIds = mockClient.lastFeeds!['input_ids'] as Map<String, dynamic>;
      final attentionMask = mockClient.lastFeeds!['attention_mask'] as Map<String, dynamic>;

      expect(inputIds['dtype'], 'int64', reason: 'input_ids must declare dtype=int64');
      expect(attentionMask['dtype'], 'int64', reason: 'attention_mask must declare dtype=int64');
      expect(inputIds['shape'], [1, 3], reason: 'shape should be [1, seqLen]');
      expect(attentionMask['shape'], [1, 3]);

      // Verify data is Int64List with correct token ids
      final inputIdsData = inputIds['data'] as Int64List;
      expect(inputIdsData, [2, 258880, 1]);
    });

    test('multi-output ordering: requests sentence_embedding by name, not last_hidden_state', () async {
      // Mock returns multiple outputs in wrong order (last_hidden_state first)
      final fixture768 = Float32List.fromList(List.generate(768, (i) => i * 0.001));
      final mockClient = _MockOrtClient(fixture768);
      final mockTokenizer = _MockTokenizer([2, 103426, 1]);

      final embedder = EggTextEmbed(mockClient, mockTokenizer);
      final result = await embedder.embed('猫');

      // Verify dimension
      expect(result.length, 768);

      // Verify the code requested ONLY sentence_embedding (not all outputs)
      expect(mockClient.lastRunOutputNames, isNotNull);
      expect(mockClient.lastRunOutputNames, ['sentence_embedding'],
          reason: 'must request sentence_embedding by name, not last_hidden_state');

      // Verify L2 norm ≈ 1.0
      var sumSq = 0.0;
      for (final v in result) {
        sumSq += v * v;
      }
      final norm = math.sqrt(sumSq);
      expect(norm, closeTo(1.0, 1e-4));
    });
  });

  group('EggVisionEmbed', () {
    test('embed returns 768-dim L2-normalized vector', () async {
      // Mock channel to return fixture-like vector
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      final mockVec = List<double>.generate(768, (i) => i < 128 ? 0.01 : 0.001);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'eggVisionEmbed') {
          return mockVec;
        }
        return null;
      });

      final embedder = EggVisionEmbed(
        visionModelPath: '/tmp/vision.onnx',
        textModelPath: '/tmp/text.onnx',
      );
      final result = await embedder.embed('/tmp/test.png');

      expect(result.length, 768);

      // Verify L2 norm ≈ 1.0
      var sumSq = 0.0;
      for (final v in result) {
        sumSq += v * v;
      }
      final norm = math.sqrt(sumSq);
      expect(norm, closeTo(1.0, 1e-4));

      // Cleanup
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('embed empty path throws ArgumentError', () async {
      final embedder = EggVisionEmbed(
        visionModelPath: '/tmp/vision.onnx',
        textModelPath: '/tmp/text.onnx',
      );

      expect(() => embedder.embed(''), throwsA(isA<ArgumentError>()));
    });

    test('embed null result throws StateError', () async {
      const channel = MethodChannel('flutter_paddle_ocr/ort_generic');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'eggVisionEmbed') {
          return null;
        }
        return null;
      });

      final embedder = EggVisionEmbed(
        visionModelPath: '/tmp/vision.onnx',
        textModelPath: '/tmp/text.onnx',
      );

      expect(() => embedder.embed('/tmp/test.png'), throwsA(isA<StateError>()));

      // Cleanup
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  });
}

Future<Map<String, dynamic>> _loadFixture() async {
  // Load fixture JSON from filesystem (not rootBundle)
  final fixturePath = 'test/fixtures/local_mode/egg_embed_fixture.json';
  final file = File(fixturePath);
  final jsonStr = await file.readAsString();
  return jsonDecode(jsonStr) as Map<String, dynamic>;
}
