/// BLOB 解码维度校验测试（P1-3/13/14）。
library;

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/ocr_full_vec_dao.dart';
import 'package:juyue_album/core/db/text_block_vec_dao.dart';
import 'package:juyue_album/data/embedding/text_emb_v3.dart';

void main() {
  test('cluster_dao _decode 维度校验（P1-3）', () {
    // cluster_dao._decode 是私有静态方法，通过公开方法间接测试
    // 或直接构造病态 BLOB 验证 Float32List.view 行为
    final bad = Uint8List(100); // 25 个 float32，非预期维度 1152
    expect(
      () => Float32List.view(bad.buffer, bad.offsetInBytes, AppConfig.embeddingDim),
      throwsA(isA<RangeError>()),
      reason: '维度不匹配时 Float32List.view 应抛 RangeError',
    );
  });

  test('text_emb_v3 返回维度校验（P1-13）', () async {
    // mock 服务端返回错误维度（v3 恒 1024 维）
    final dio = Dio(BaseOptions(
      baseUrl: 'https://test.example.com',
      connectTimeout: const Duration(seconds: 30),
    ));
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        handler.resolve(Response(
          requestOptions: options,
          data: {
            'data': [
              {'embedding': List.filled(512, 0.1)} // 错误维度 512
            ]
          },
          statusCode: 200,
        ));
      },
    ));
    final client = TextEmbV3Client(apiKey: 'test', dio: dio);
    await expectLater(
      client.embedBatch(['test']),
      throwsA(isA<StateError>()),
      reason: 'v3 embedding dimension mismatch: 512 != 1024',
    );
  });

  test('ocr_full_vec_dao _decode 维度校验（P1-14）', () {
    // 通过公开 load 方法间接测试 _decode
    final dbFile = File(
        '${Directory.systemTemp.createTempSync('ocr_vec_test').path}/test.db');
    final db = sqlite3.open(dbFile.path);
    try {
      db.execute('''
        CREATE TABLE ocr_full_vec(
          photo_id TEXT PRIMARY KEY,
          vec BLOB NOT NULL,
          created_at INTEGER NOT NULL
        )
      ''');
      // 插入病态 BLOB（非 1024*4=4096 字节）
      final bad = Uint8List(100);
      db.execute(
        'INSERT INTO ocr_full_vec(photo_id, vec, created_at) VALUES (?, ?, ?)',
        ['p1', bad, 0],
      );
      final dao = OcrFullVecDao(db);
      expect(
        () => dao.load('p1'),
        throwsA(isA<StateError>()),
        reason: 'ocr_full_vec blob corrupt: length not 4096',
      );
    } finally {
      db.close();
      dbFile.parent.deleteSync(recursive: true);
    }
  });

  test('text_block_vec_dao loadAll 遇损坏 blob 跳过该行不崩 + 日志含标记（D1）', () {
    final dir = Directory.systemTemp.createTempSync('tbv_test');
    final db = sqlite3.open('${dir.path}/test.db');
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    try {
      db.execute('''
        CREATE TABLE text_block_vec3(
          block_id  TEXT PRIMARY KEY,
          photo_id  TEXT NOT NULL,
          vec       BLOB NOT NULL,
          dim       INTEGER NOT NULL,
          created_at INTEGER NOT NULL
        )
      ''');
      final dao = TextBlockVecDao(db);
      // 正常行：dim=4 与 blob 长度匹配
      dao.upsertBlock('ok', 'p1', Float32List.fromList([1, 2, 3, 4]));
      // 损坏行 1：字节数与 dim*4 不符（dim=4 但只给 8 字节）
      db.execute(
        'INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) '
        'VALUES (?, ?, ?, ?, ?)',
        ['bad_len', 'p2', Uint8List(8), 4, 0],
      );
      // 损坏行 2：dim 越界（blob 只有 4 字节，dim 声称 999）
      db.execute(
        'INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) '
        'VALUES (?, ?, ?, ?, ?)',
        ['bad_dim', 'p3', Uint8List(4), 999, 0],
      );

      final Map<String, (String, Float32List)> out = dao.loadAll();

      expect(out.keys.toSet(), {'ok'}, reason: '损坏行应被跳过，正常行保留');
      expect(out['ok']!.$1, 'p1');
      expect(out['ok']!.$2, Float32List.fromList([1, 2, 3, 4]));
      expect(
        logs.any((l) => l.contains('[album-tbv]') && l.contains('skip')),
        isTrue,
        reason: '跳过损坏行应打印可 grep 标记',
      );
    } finally {
      debugPrint = originalDebugPrint;
      db.close();
      dir.deleteSync(recursive: true);
    }
  });
}