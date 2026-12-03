/// OCR 全文向量维度推断测试（2026-10-28 本地档聚类解堵）：
/// openAt 从库中多数派维度推断 expectedDim，解本地档 768 vs 云档 1024 不匹配。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  group('ocr_full_vec dim inference', () {
    late File dbFile;
    Directory? tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('ocrdim');
      dbFile = File(
          '${tmpDir!.path}/album.db');
    });

    tearDown(() {
      if (dbFile.existsSync()) {
        dbFile.deleteSync(recursive: true);
      }
      tmpDir?.deleteSync(recursive: true);
    });

    test('768-d rows → loadAll works, returns 768-d vectors', () {
      final db = AppDatabase.openAt(dbFile);
      // Insert two 768-d rows (3072-byte blobs).
      final v1 = Float32List(768)..[0] = 1.0;
      final v2 = Float32List(768)..[0] = 2.0;
      db.ocrFullVec.upsert('p1', v1);
      db.ocrFullVec.upsert('p2', v2);
      db.close();

      // Reopen via openAt, should infer 768.
      final db2 = AppDatabase.openAt(dbFile);
      final all = db2.ocrFullVec.loadAll();
      expect(all.length, 2);
      expect(all['p1']!.length, 768);
      expect(all['p1']![0], 1.0);
      expect(all['p2']!.length, 768);
      expect(all['p2']![0], 2.0);
      db2.close();
    });

    test('1024-d rows (default) → loadAll works, returns 1024-d vectors', () {
      final db = AppDatabase.openAt(dbFile);
      // Insert 1024-d rows (4096-byte blobs).
      final v1 = Float32List(1024)..[0] = 3.0;
      db.ocrFullVec.upsert('p1', v1);
      db.close();

      // Reopen via openAt, should infer 1024.
      final db2 = AppDatabase.openAt(dbFile);
      final all = db2.ocrFullVec.loadAll();
      expect(all.length, 1);
      expect(all['p1']!.length, 1024);
      expect(all['p1']![0], 3.0);
      db2.close();
    });

    test('mixed: majority wins, loadAll throws on mismatched row', () {
      final db = AppDatabase.openAt(dbFile);
      // Insert one 768-d + three 1024-d rows.
      // Majority (4096 bytes) wins → expectedDim=1024.
      final v768 = Float32List(768)..[0] = 1.0;
      final v1024a = Float32List(1024)..[0] = 2.0;
      final v1024b = Float32List(1024)..[0] = 3.0;
      final v1024c = Float32List(1024)..[0] = 4.0;

      // Insert raw blobs directly to bypass OcrFullVecDao dimension check.
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p768', v768.buffer.asUint8List(), 0]);
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p1024a', v1024a.buffer.asUint8List(), 0]);
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p1024b', v1024b.buffer.asUint8List(), 0]);
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p1024c', v1024c.buffer.asUint8List(), 0]);
      db.close();

      // Reopen → majority inference picks 1024.
      final db2 = AppDatabase.openAt(dbFile);
      // loadAll iterates all rows, hitting _decode for the 768-d row → throws.
      expect(() => db2.ocrFullVec.loadAll(), throwsStateError);
      db2.close();
    });

    test('empty table → no throw, loadAll empty', () {
      final db = AppDatabase.openAt(dbFile);
      // Empty table → default 1024.
      final all = db.ocrFullVec.loadAll();
      expect(all, isEmpty);
      db.close();
    });
  
    test('平局：768/1024 各一行时确定选 1024（n DESC）', () {
      final db = AppDatabase.openAt(dbFile);
      final v768 = Float32List(768)..[0] = 1.0;
      final v1024 = Float32List(1024)..[0] = 2.0;
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p768', v768.buffer.asUint8List(), 0]);
      db.db.execute(
          'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
          ['p1024', v1024.buffer.asUint8List(), 0]);
      db.close();
      final db2 = AppDatabase.openAt(dbFile);
      addTearDown(db2.close);
      // 锁平局方向（复审 F-1）：_decode 的消息含 '!= 4096'——只有推断
      // 维度=1024（n DESC 胜出）时 768 行（3072 字节）才报 3072 != 4096；
      // 若平局方向翻转为 n ASC（推断 768），1024 行报 4096 != 3072，必挂。
      expect(
          () => db2.ocrFullVec.loadAll(),
          throwsA(isA<StateError>().having(
              (e) => e.message, 'message', contains('!= 4096'))),
          reason: '推断维度=1024 时 768 行必须触发维度不符（3072 != 4096）');
    });
});
}