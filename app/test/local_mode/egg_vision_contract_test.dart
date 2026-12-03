import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EggVision fusion contract', () {
    test('fixture locks soft-token id scheme and embedding dimensions', () async {
      // Load fixture documenting the Kotlin↔Dart interface contract
      final fixturePath = 'test/fixtures/local_mode/egg_vision_fusion_fixture.json';
      final file = File(fixturePath);
      final jsonStr = await file.readAsString();
      final fixture = jsonDecode(jsonStr) as Map<String, dynamic>;

      // Verify soft_token_id is 258880 (<img> token for EmbeddingGemma-2)
      expect(fixture['soft_token_id'], 258880);

      // Verify n_features (vision encoder patch count)
      final nFeatures = fixture['n_features'] as int;
      expect(nFeatures, 64);

      // Verify input_ids structure: [BOS=2] + [258880=<img>]×nFeatures + [text_tokens..., EOS=1]
      final inputIds = (fixture['input_ids'] as List).cast<int>();
      expect(inputIds.length, 2 + nFeatures + 2); // BOS + soft*nFeatures + 2 text tokens + EOS
      expect(inputIds.first, 2); // BOS
      expect(inputIds.last, 1); // EOS

      // Verify all middle positions (except last 3) are soft tokens
      for (var i = 1; i < 1 + nFeatures; i++) {
        expect(inputIds[i], 258880, reason: 'position $i should be soft token 258880');
      }

      // Verify text tokens before EOS (103426, 51071 = "一张照片")
      expect(inputIds[inputIds.length - 3], 103426);
      expect(inputIds[inputIds.length - 2], 51071);

      // Verify embedding dimensions
      final embeddingFirst128 = (fixture['embedding_first_128'] as List).cast<double>();
      expect(embeddingFirst128.length, 128);

      // Verify embedding norm is documented
      expect(fixture['embedding_norm'], isA<num>());
    });
  });
}
