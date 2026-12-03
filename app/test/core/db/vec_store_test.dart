import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('vec_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('schema 迁移创建向量表（活表 + 当前 user_version）', () {
    final tables = db.db
        .select(
            "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE '%_vec'")
        .map((r) => r['name'] as String)
        .toSet();
    expect(tables, containsAll(['visual_vec', 'ocr_full_vec']));
    final uv = db.db.select('PRAGMA user_version').first.values.first as int;
    expect(uv, AppDatabase.schemaVersion);
  });

  test('BLOB 编解码 roundtrip', () {
    final v = Float32List.fromList(
        List.generate(2048, (i) => (i % 17) * 0.25 - 2.0));
    db.visualVec.upsert('p1', v);
    final out = db.visualVec.get('p1')!;
    expect(out.length, 2048);
    // float32 精度内一致。
    for (var i = 0; i < 2048; i++) {
      expect((out[i] - v[i]).abs() < 1e-6, isTrue);
    }
  });

  test('余弦：平行=1、正交=0、反向=-1', () {
    final a = Float32List.fromList([1, 0, 0, 0]);
    final b = Float32List.fromList([0, 5, 0, 0]);
    final c = Float32List.fromList([-3, 0, 0, 0]);
    db.visualVec.upsert('par', Float32List.fromList([2, 0, 0, 0]));
    db.visualVec.upsert('ort', b);
    db.visualVec.upsert('opp', c);

    final hits = db.visualVec.topK(a, 3);
    expect(hits[0].photoId, 'par');
    expect(hits[0].score, closeTo(1.0, 1e-6));
    final byId = {for (final h in hits) h.photoId: h.score};
    expect(byId['ort'], closeTo(0.0, 1e-6));
    expect(byId['opp'], closeTo(-1.0, 1e-6));
  });

  test('断点续跑游标 + 批量 upsert', () {
    final rows = List.generate(
        600,
        (i) => (
          photoId: 'p$i',
          vec: Float32List.fromList(List.filled(8, i.toDouble())),
        ),
      );
    db.visualVec.upsertAll(rows);
    expect(db.visualVec.count(), 600);
    expect(db.visualVec.donePhotoIds().length, 600);
    // 覆盖 upsert。
    db.visualVec.upsert('p0', Float32List.fromList(List.filled(8, 9.0)));
    expect(db.visualVec.count(), 600);
    expect(db.visualVec.get('p0')![0], 9.0);
  });

  test('loadIds 仅返回 id 集合（T6）', () {
    // 空表。
    expect(db.visualVec.loadIds(), isEmpty);

    // 单行。
    db.visualVec.upsert('solo', Float32List.fromList([1, 2, 3, 4]));
    final ids1 = db.visualVec.loadIds();
    expect(ids1, {'solo'});
    // 类型断言：返回 Set<String>，不含向量数据。
    expect(ids1, isA<Set<String>>());

    // 多行。
    db.visualVec.upsert('p1', Float32List.fromList([1, 0, 0, 0]));
    db.visualVec.upsert('p2', Float32List.fromList([0, 1, 0, 0]));
    db.visualVec.upsert('p3', Float32List.fromList([0, 0, 1, 0]));
    final ids3 = db.visualVec.loadIds();
    expect(ids3, containsAll(['solo', 'p1', 'p2', 'p3']));
    expect(ids3.length, 4);
  });

  test('loadIds 与 loadAll 一致性', () {
    final rows = List.generate(
        50,
        (i) => (
          photoId: 'pid_$i',
          vec: Float32List.fromList(List.filled(2048, i.toDouble())),
        ),
      );
    db.visualVec.upsertAll(rows);
    final idsOnly = db.visualVec.loadIds();
    final allKeys = db.visualVec.loadAll().keys.toSet();
    expect(idsOnly, allKeys);
  });
}
