import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('vec_mixed_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('topK 跳过异维向量，返回同维结果', () {
    // Seed 3 rows dim=768 + 2 rows dim=1152 (dim column must match bytes)
    final v768 = Float32List.fromList(List.filled(768, 1.0));
    final v1152 = Float32List.fromList(List.filled(1152, 2.0));

    db.visualVec.upsert('p768_a', v768);
    db.visualVec.upsert('p768_b', v768);
    db.visualVec.upsert('p768_c', v768);
    db.visualVec.upsert('p1152_a', v1152);
    db.visualVec.upsert('p1152_b', v1152);

    expect(db.visualVec.count(), 5);

    // Query with 768-dim vector, k=3
    final q768 = Float32List.fromList(List.filled(768, 1.0));
    final hits = db.visualVec.topK(q768, 3);

    // Should return 3 hits from 768 rows, NO throw
    expect(hits.length, 3);
    expect(hits.every((h) => h.photoId.startsWith('p768_')), isTrue);

    // All hits should be from 768 rows (skipped 1152 rows)
    final hitIds = hits.map((h) => h.photoId).toSet();
    expect(hitIds, containsAll(['p768_a', 'p768_b', 'p768_c']));
  });

  test('topK 全匹配 corpus 不变行为（回归锁）', () {
    final v = Float32List.fromList(List.filled(768, 1.0));
    db.visualVec.upsert('p1', v);
    db.visualVec.upsert('p2', v);
    db.visualVec.upsert('p3', v);

    final q = Float32List.fromList(List.filled(768, 1.0));
    final hits = db.visualVec.topK(q, 3);

    expect(hits.length, 3);
    expect(hits.every((h) => h.score > 0.9), isTrue);
  });
}