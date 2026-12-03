/// 全文向量补嵌测试（2026-09-27 ocrvec 前置步骤 backfillOcrFullVecs）：
/// 有 ocr_meta 文本但无 ocr_full_vec 行 → 调 embedding（截 1500 字）落表；
/// 已有行跳过（幂等增量），空文本图不进。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;
  final calls = <List<String>>[];

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('bfv');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
    calls.clear();
  });

  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  void seedOcr(String id, String text, {int nBlocks = 5}) {
    db.db.execute(
        "INSERT INTO ocr_meta(photo_id, text, density, n_blocks, status, source, created_at) "
        "VALUES (?, ?, 0.1, ?, 'done', 'mlkit', 0)",
        [id, text, nBlocks]);
  }

  Future<List<Float32List>> fake(List<String> texts) async {
    calls.add(texts);
    return [
      for (final t in texts)
        // 返回 1024 维向量（OCR 全文向量恒 1024 维）
        Float32List(1024)..[0] = t.length.toDouble()..[1] = 1.0,
    ];
  }

  test('无行→调（截 1500）；有行/空文本→跳过', () async {
    seedOcr('p_long', 'a' * 2000);
    seedOcr('p_done', 'y');
    seedOcr('p_empty', '', nBlocks: 0);
    // 已有行（1024 维）
    final vDone = Float32List(1024)..[0] = 9.0;
    db.ocrFullVec.upsert('p_done', vDone);

    final n = await backfillOcrFullVecs(db, fake);
    expect(n, 1);
    // 只调了一次、只含 p_long、且截断到 1500。
    expect(calls, [
      ['a' * 1500]
    ]);
    final v = db.ocrFullVec.load('p_long');
    expect(v, isNotNull);
    expect(v!.length, 1024);
    expect(v[0], 1500.0); // 假 client 回填长度——证明用的是截断后文本
    // 已有行不被覆盖。
    expect(db.ocrFullVec.load('p_done')![0], 9.0);
    expect(db.ocrFullVec.count(), 2);
  });

  test('二次运行幂等：全部有行 → 0 次调用', () async {
    seedOcr('p1', 'x');
    seedOcr('p2', 'z');
    await backfillOcrFullVecs(db, fake);
    expect(calls.length, 1); // 一批 20 内两条同批
    calls.clear();

    final n2 = await backfillOcrFullVecs(db, fake);
    expect(n2, 0);
    expect(calls, isEmpty);
  });

  test('批失败不中断：行保持缺失，下轮重试', () async {
    seedOcr('p1', 'x');
    Future<List<Float32List>> boom(List<String> texts) async => throw 'net';
    final n = await backfillOcrFullVecs(db, boom);
    expect(n, 1); // 报告了 todo 数
    expect(db.ocrFullVec.count(), 0); // 未落行，可重试

    final n2 = await backfillOcrFullVecs(db, fake);
    expect(n2, 1);
    expect(db.ocrFullVec.count(), 1);
  });
}
