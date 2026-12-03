import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/local_mode/local_vec_purge.dart';

void main() {
  Directory? tmpDir;
  late File dbFile;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('vec_purge_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('purgeForeignVisualVecs 删除异维行，返回删除数', () {
    // Seed local-db-shaped table: 768×2 + 1152×2
    final v768 = Float32List.fromList(List.filled(768, 1.0));
    final v1152 = Float32List.fromList(List.filled(1152, 2.0));

    db.visualVec.upsert('p768_a', v768);
    db.visualVec.upsert('p768_b', v768);
    db.visualVec.upsert('p1152_a', v1152);
    db.visualVec.upsert('p1152_b', v1152);

    expect(db.visualVec.count(), 4);

    final deleted = purgeForeignVisualVecs(db);
    expect(deleted, 2);

    // Remaining rows all dim=768
    expect(db.visualVec.count(), 2);
    final remaining = db.db.select('SELECT photo_id, dim FROM visual_vec');
    expect(remaining.every((r) => r['dim'] == 768), isTrue);
  });

  test('purgeForeignVisualVecs 幂等：二次调用返回 0', () {
    final v768 = Float32List.fromList(List.filled(768, 1.0));
    final v1152 = Float32List.fromList(List.filled(1152, 2.0));

    db.visualVec.upsert('p768', v768);
    db.visualVec.upsert('p1152', v1152);

    final first = purgeForeignVisualVecs(db);
    expect(first, 1);

    final second = purgeForeignVisualVecs(db);
    expect(second, 0);
  });
}