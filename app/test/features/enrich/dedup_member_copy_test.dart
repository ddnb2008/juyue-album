/// dedup 成员拷贝护栏单测（2026-09-28 B7-b）：缺啥补啥，已有资产不覆盖。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('album_mcopy');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}m.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  PhotoMeta mk(String id) => PhotoMeta(
      id: id, path: id, sha256: id, modality: MediaModality.photo);

  test('成员缺啥补啥：已有资产不被代表覆盖，缺失的拷贝', () {
    // 代表四类资产齐全
    db.visualVec.upsert('keep', Float32List.fromList([1, 0]));
    // OCR 全文向量（1024 维）
    final vOcrA = Float32List(1024);
    for (var i = 0; i < 512; i++) {
      vOcrA[i] = 0.5 + i * 0.001;
    }
    db.ocrFullVec.upsert('keep', vOcrA);
    db.ocrMeta.upsert(const OcrRow(
        photoId: 'keep',
        text: 'hello',
        density: 0.3,
        nBlocks: 2,
        status: 'done',
        source: 'enrich_fc'));
    db.photoTag.upsert(const PhotoTagRow(
        photoId: 'keep',
        mainTag: 1,
        subTags: [],
        scores: [],
        rawTags: [['cat', 0.2]],
        quality: 0));
    // 成员 m1：已有自己的向量（不得被 keep 覆盖）
    db.visualVec.upsert('m1', Float32List.fromList([0, 1]));
    // 成员 m2：全缺（全拷）
    applyDedupMemberCopies(db, [mk('m1'), mk('m2')],
        {'m1': 'keep', 'm2': 'keep'});

    expect(db.visualVec.get('m1')![0], 0.0); // m1 保留自身向量
    expect(db.visualVec.get('m1')![1], 1.0);
    expect(db.visualVec.get('m2')![0], 1.0); // m2 拷到代表向量
    expect(db.ocrMeta.get('m2')!.text, 'hello');
    expect(db.ocrMeta.get('m2')!.source, 'enrich_fc_copy'); // 拷贝留痕
    // m1 缺 OCR/全文向量/tags——缺啥补啥：这些也补齐（OCR 拷贝留痕）
    expect(db.ocrMeta.get('m1')!.text, 'hello');
    expect(db.ocrMeta.get('m1')!.source, 'enrich_fc_copy');
    expect(db.ocrFullVec.load('m1'), isNotNull);
    expect(db.ocrFullVec.load('m2'), isNotNull);
    expect(db.photoTag.get('m2')!.rawTags, isNotEmpty);

    // 已有资产的成员不被覆盖：给 m3 预置自己的 OCR 与 tags 再跑
    db.ocrMeta.upsert(const OcrRow(
        photoId: 'm3',
        text: 'own',
        density: 0.9,
        nBlocks: 9,
        status: 'done',
        source: 'enrich_fc'));
    db.photoTag.upsert(const PhotoTagRow(
        photoId: 'm3',
        mainTag: 2,
        subTags: [],
        scores: [],
        rawTags: [['own', 0.9]],
        quality: 0));
    applyDedupMemberCopies(db, [mk('m3')], {'m3': 'keep'});
    expect(db.ocrMeta.get('m3')!.text, 'own');
    expect(db.photoTag.get('m3')!.mainTag, 2);
    expect(db.visualVec.get('m3')![0], 1.0); // m3 缺向量 → 补代表的
  });
}
