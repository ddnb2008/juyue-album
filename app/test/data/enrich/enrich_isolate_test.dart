import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/data/enrich/enrich_isolate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('enrichOneRaw (HTTP on main isolate)', () {
    test('429 response throws EnrichHttpException with isRateLimited=true',
        () async {
      // Start mock server that returns 429 with Retry-After header
      final server = await HttpServer.bind('127.0.0.1', 0);
      final port = server.port;

      server.listen((request) async {
        // Drain request body
        await request.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        request.response.statusCode = 429;
        request.response.headers.set('Retry-After', '60');
        request.response.write('Rate limited');
        await request.response.close();
      });

      final client = EnrichClient(
        url: 'http://127.0.0.1:$port/api/v1/enrich',
        token: 'test-token',
        timeout: const Duration(seconds: 5),
      );

      try {
        await client.enrichOneRaw(
          photoId: 'test-photo',
          uploadBytes: Uint8List.fromList([1, 2, 3]),
          width: 100,
          height: 100,
        );
        fail('Should have thrown EnrichHttpException');
      } catch (e) {
        expect(e, isA<EnrichHttpException>());
        final httpErr = e as EnrichHttpException;
        expect(httpErr.statusCode, 429);
        expect(httpErr.isRateLimited, true);
        expect(httpErr.retryAfter, isNotNull);
        expect(httpErr.retryAfter!.inSeconds, 60);
      } finally {
        client.close();
        await server.close(force: true);
      }
    });

    test('200 response returns raw JSON string', () async {
      final server = await HttpServer.bind('127.0.0.1', 0);
      final port = server.port;

      final expectedJson = {
        'ok': true,
        'tags': [
          ['cat', 0.9]
        ],
        'top': 'cat',
        'main_tag': 0,
        'ocr': {'text': 'test', 'n_blocks': 1, 'mean_score': 0.8},
        'partial': <String>[],
        'ocr_vec': null,
        'visual_vec': [0.1, 0.2],
        'faces': <dynamic>[],
      };

      server.listen((request) async {
        await request.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        request.response.statusCode = 200;
        request.response.headers.set('Content-Type', 'application/json');
        request.response.write(jsonEncode(expectedJson));
        await request.response.close();
      });

      final client = EnrichClient(
        url: 'http://127.0.0.1:$port/api/v1/enrich',
        token: 'test-token',
        timeout: const Duration(seconds: 5),
      );

      try {
        final jsonStr = await client.enrichOneRaw(
          photoId: 'test-photo',
          sha256: 'abc123',
          uploadBytes: Uint8List.fromList([1, 2, 3]),
          width: 100,
          height: 100,
        );

        // Verify it's valid JSON and matches expected
        final parsed = jsonDecode(jsonStr) as Map<String, dynamic>;
        expect(parsed['ok'], true);
        expect(parsed['top'], 'cat');
        expect(parsed['tags'], isA<List>());
      } finally {
        client.close();
        await server.close(force: true);
      }
    });
  });

  group('parseEnrichResponseIsolated (parse-only offload)', () {
    test('happy path: full EnrichResult with vectors, forceIsolate=true',
        () async {
      // Build a full fake enrich JSON body
      final ocrVec = List<double>.generate(1024, (i) => i * 0.001);
      final visualVec = List<double>.generate(1152, (i) => i * 0.002);
      final jsonStr = jsonEncode({
        'ok': true,
        'tags': [
          ['cat', 0.9],
          ['animal', 0.8],
        ],
        'top': 'cat',
        'main_tag': 0,
        'ocr': {
          'text': 'hello world',
          'n_blocks': 3,
          'mean_score': 0.85,
          'density': 0.5,
        },
        'partial': ['ocr:x', 'vis:y'],
        'ocr_vec': ocrVec,
        'visual_vec': visualVec,
        'faces': <dynamic>[],
      });

      // forceIsolate=true to exercise real Isolate.run path
      final result = await parseEnrichResponseIsolated(jsonStr, forceIsolate: true);

      expect(result.tags.length, 2);
      expect(result.tags[0][0], 'cat');
      expect(result.tags[0][1], 0.9);
      expect(result.tags[1][0], 'animal');
      expect(result.top, 'cat');
      expect(result.mainTag, 0);
      expect(result.ocrText, 'hello world');
      expect(result.nBlocks, 3);
      expect(result.meanScore, 0.85);
      expect(result.density, 0.5);
      expect(result.partial.length, 2);
      expect(result.partial[0], 'ocr:x');
      expect(result.partial[1], 'vis:y');

      // Verify Float32List vectors
      expect(result.ocrVec, isNotNull);
      expect(result.ocrVec, isA<Float32List>());
      expect(result.ocrVec!.length, 1024);
      expect(result.ocrVec![0], closeTo(0.0, 0.001));
      expect(result.ocrVec![100], closeTo(0.1, 0.001));

      expect(result.visualVec, isNotNull);
      expect(result.visualVec, isA<Float32List>());
      expect(result.visualVec!.length, 1152);
      expect(result.visualVec![0], closeTo(0.0, 0.001));
      expect(result.visualVec![100], closeTo(0.2, 0.001));

      expect(result.faces, isEmpty);
    });

    test('parse failure inside isolate propagates across boundary',
        () async {
      // ok!=true body should throw inside isolate
      final jsonStr = jsonEncode({
        'ok': false,
        'error': 'test error',
      });

      try {
        await parseEnrichResponseIsolated(jsonStr, forceIsolate: true);
        fail('Should have thrown');
      } catch (e) {
        // Exception propagates across isolate boundary
        expect(e, isA<Exception>());
        expect(e.toString(), contains('enrich failed'));
        expect(e.toString(), contains('test error'));
      }
    });

    test('test bypass: FLUTTER_TEST env var skips isolate', () async {
      // In test environment (FLUTTER_TEST set), should bypass isolate
      // unless forceIsolate=true
      final jsonStr = jsonEncode({
        'ok': true,
        'tags': <dynamic>[],
        'top': null,
        'main_tag': null,
        'ocr': {'text': '', 'n_blocks': 0},
        'partial': <String>[],
        'ocr_vec': null,
        'visual_vec': null,
        'faces': <dynamic>[],
      });

      // Default (no forceIsolate) should work in test env
      final result = await parseEnrichResponseIsolated(jsonStr);
      // parseEnrichResponse throws if ok!=true, so reaching here means ok was true
      expect(result.tags, isEmpty);
    });
  });

  group('parseEnrichResponse (shared parse source)', () {
    test('extracts partial list correctly', () {
      final jsonStr = jsonEncode({
        'ok': true,
        'tags': <dynamic>[],
        'top': null,
        'main_tag': null,
        'ocr': {'text': '', 'n_blocks': 0},
        'partial': ['ocr:x', 'vis:y'],
        'ocr_vec': null,
        'visual_vec': null,
        'faces': <dynamic>[],
      });

      final result = EnrichClient.parseEnrichResponse(jsonStr);

      expect(result.partial, isNotNull);
      expect(result.partial.length, 2);
      expect(result.partial[0], 'ocr:x');
      expect(result.partial[1], 'vis:y');
    });
  });
}
