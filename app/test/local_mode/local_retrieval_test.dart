import 'dart:typed_data';

import 'package:juyue_album/features/local_mode/local_retrieval.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/core/db/ocr_full_vec_dao.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

/// Mock text embed function factory.
Future<Float32List> Function(String) makeMockEmbed(Float32List vec) {
  return (String text) async => vec;
}

void main() {
  group('LocalRetrievalRunner', () {
    late Database db;
    late VecStore visualVec;
    late OcrFullVecDao ocrVec;
    late Future<Float32List> Function(String) textEmbed;

    setUp(() {
      db = sqlite3.openInMemory();
      db.execute('''
        CREATE TABLE visual_vec (
          photo_id TEXT PRIMARY KEY,
          vec BLOB,
          dim INTEGER,
          model TEXT,
          created_at INTEGER
        )
      ''');
      db.execute('''
        CREATE TABLE ocr_full_vec (
          photo_id TEXT PRIMARY KEY,
          vec BLOB,
          created_at INTEGER
        )
      ''');
      visualVec = VecStore(db);
      ocrVec = OcrFullVecDao(db, expectedDim: 768);
    });

    tearDown(() {
      db.close();
    });

    Float32List makeVec(double v0, double v1, double v2) {
      // 768-dim vector: first 3 slots set, rest zero
      final vec = Float32List(768);
      vec[0] = v0;
      vec[1] = v1;
      vec[2] = v2;
      return vec;
    }

    test('run returns non-empty items with correct metadata', () async {
      // Setup: 3 visual + 2 ocr vectors
      visualVec.upsert('p1', makeVec(1.0, 0.0, 0.0));
      visualVec.upsert('p2', makeVec(0.0, 1.0, 0.0));
      visualVec.upsert('p3', makeVec(0.0, 0.0, 1.0));
      ocrVec.upsert('o1', makeVec(0.5, 0.5, 0.0));
      ocrVec.upsert('o2', makeVec(0.0, 0.5, 0.5));

      // Query: aligned with p1
      final queryVec = makeVec(1.0, 0.0, 0.0);
      textEmbed = makeMockEmbed(queryVec);

      final runner = LocalRetrievalRunner(
        textEmbed: textEmbed,
        visualVec: visualVec,
        ocrVec: ocrVec,
      );

      final result = await runner.run('测试查询');

      expect(result.verdict, 'ok');
      expect(result.mode, 'local');
      expect(result.tier, 'vector_only');
      expect(result.items.isNotEmpty, true);
      expect(result.items.every((i) => i.source == 'local_fused'), true);
    });

    test('empty DB returns no_result', () async {
      final queryVec = makeVec(1.0, 0.0, 0.0);
      textEmbed = makeMockEmbed(queryVec);

      final runner = LocalRetrievalRunner(
        textEmbed: textEmbed,
        visualVec: visualVec,
        ocrVec: ocrVec,
      );

      final result = await runner.run('测试');

      expect(result.verdict, 'no_result');
      expect(result.items.isEmpty, true);
    });

    test('non-768 query vector throws StateError', () async {
      final badVec = Float32List(512); // wrong dim
      textEmbed = makeMockEmbed(badVec);

      final runner = LocalRetrievalRunner(
        textEmbed: textEmbed,
        visualVec: visualVec,
        ocrVec: ocrVec,
      );

      expect(() => runner.run('测试'), throwsStateError);
    });

    test('OcrFullVecDao.loadAll with expectedDim:768 reads correctly', () {
      // Insert 3 rows of 768-dim vectors
      final v1 = makeVec(1.0, 2.0, 3.0);
      final v2 = makeVec(4.0, 5.0, 6.0);
      final v3 = makeVec(7.0, 8.0, 9.0);
      ocrVec.upsert('a', v1);
      ocrVec.upsert('b', v2);
      ocrVec.upsert('c', v3);

      final loaded = ocrVec.loadAll();
      expect(loaded.length, 3);
      expect(loaded['a']![0], v1[0]);
      expect(loaded['a']![1], v1[1]);
      expect(loaded['a']![2], v1[2]);
      expect(loaded['b']![0], v2[0]);
      expect(loaded['c']![0], v3[0]);
    });
  });
}
