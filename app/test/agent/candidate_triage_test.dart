import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/features/agent/candidate_triage.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('triage_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });
  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('LOW 先行：视觉类+done OCR≤30 → LOW，即使 modality 误标 document', () {
    final r = triageOne('x', (modality: 'document', carrier: '', textDominant: 0), 4,
        (status: 'done', len: 20));
    expect(r.klass, CandidateClass.low);
    expect(r.category, '宠物');
  });

  test('缺 OCR 行 → UNKNOWN；文档票据 tag → HIGH', () {
    expect(triageOne('x', (modality: 'photo', carrier: '', textDominant: 0), 3, null).klass,
        CandidateClass.unknown);
    expect(
        triageOne('x', (modality: 'photo', carrier: '', textDominant: 0), 1, null).klass,
        CandidateClass.high);
    expect(
        triageOne('x', (modality: 'photo', carrier: '', textDominant: 0), 1, null).category,
        '文档票据');
  });

  test('HIGH 判据：doc carrier / 文字主导+长 OCR / document modality', () {
    expect(triageOne('x', (modality: 'photo', carrier: 'doc', textDominant: 0), 7, null).klass,
        CandidateClass.high);
    expect(
        triageOne('x', (modality: 'photo', carrier: '', textDominant: 1), 7,
                (status: 'done', len: 60))
            .klass,
        CandidateClass.high);
    expect(
        triageOne('x', (modality: 'document', carrier: '', textDominant: 0), 7, null).klass,
        CandidateClass.high);
  });

  test('批量：三表各一次 IN 查询，miss 行落 UNKNOWN，category 落八类词表', () {
    for (final id in ['a', 'b', 'c']) {
      db.photoMeta.upsert(h.makePhoto(id));
    }
    db.photoTag.upsertMainTag('a', 4);
    db.ocrMeta.upsert(_ocr('a', '短', 'done'));
    final rows = triageCandidates(db, ['a', 'b', 'missing']);
    expect(rows['a']!.klass, CandidateClass.low);
    expect(rows['b']!.klass, CandidateClass.unknown);
    expect(rows['missing']!.klass, CandidateClass.unknown);
    expect(rows['missing']!.category, '其他');
  });

  test('F10(c): imported-OCR LOW case', () {
    final r = triageOne('x', (modality: 'photo', carrier: '', textDominant: 0), 4,
        (status: 'imported', len: 25));
    expect(r.klass, CandidateClass.low);
    expect(r.category, '宠物');
  });

  test('F10(d): triageCandidates queryLog parameter', () {
    for (final id in ['a', 'b', 'c']) {
      db.photoMeta.upsert(h.makePhoto(id));
    }
    final queryLog = <String>[];
    triageCandidates(db, ['a', 'b', 'c'], queryLog: queryLog);
    // G6: assert exactly 3 entries AND that they contain 'photo_meta', 'photo_tag', 'ocr_meta' one each
    // (locks one-SELECT-per-table, kills the 3-identical-queries pass-through)
    expect(queryLog.length, 3);
    expect(queryLog.where((q) => q.contains('photo_meta')).length, 1);
    expect(queryLog.where((q) => q.contains('photo_tag')).length, 1);
    expect(queryLog.where((q) => q.contains('ocr_meta')).length, 1);
  });
}

OcrRow _ocr(String id, String text, String status) => OcrRow(
    photoId: id, text: text, density: 0, nBlocks: 1, status: status, source: 'test');
