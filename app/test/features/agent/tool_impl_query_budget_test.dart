/// 内联 OCR 预算对照开关：仅调试包生效的 int.fromEnvironment 接缝。
/// 夹具全合成，零用户库内容入仓；断言只走 appendDocInlineOcr 返回值。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/tool_impl_query.dart';

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  PhotoMeta doc(String id) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.document,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 30),
      );

  void seed(String id, int length) {
    db.photoMeta.upsert(doc(id));
    db.ocrMeta.upsert(OcrRow(
      photoId: id,
      text: ('X' * length),
      density: 0.5,
      nBlocks: 3,
      status: 'done',
      source: 'synthetic',
    ));
  }

  test('(a) budget:120 只内联第一篇，第二篇降级为 get_photo_details 提示', () {
    // 每篇 80 字符 + 围栏/分隔（16+22+1）≈119 < 120，两篇合计 > 120：
    // 恰好只容纳第一篇（预算比较是 <=）。
    seed('budgetDocA', 80);
    seed('budgetDocB', 80);
    final out = appendDocInlineOcr('BASE', [doc('budgetDocA'), doc('budgetDocB')],
        h.toolDeps(db),
        budget: 120);
    expect(out, contains('--- budgetDocA OCR ---'));
    expect(out, isNot(contains('--- budgetDocB OCR ---')));
    expect(
        out, contains('budgetDocB ocr:80字（get_photo_details 读全文）'));
  });

  test('(b) budget 省略且无覆盖时沿用 6000 默认，两篇都内联', () {
    seed('defaultDocA', 200);
    seed('defaultDocB', 200);
    final out = appendDocInlineOcr(
        'BASE', [doc('defaultDocA'), doc('defaultDocB')], h.toolDeps(db));
    expect(out, contains('--- defaultDocA OCR ---'));
    expect(out, contains('--- defaultDocB OCR ---'));
    expect(out, isNot(contains('get_photo_details 读全文')));
  });

  test('(c) 源码锁：仅调试包生效的 fromEnvironment 接缝逐字在场', () {
    final src = File(
            'lib/features/agent/tool_impl_query.dart')
        .readAsStringSync();
    expect(src,
        contains("kDebugMode ? const int.fromEnvironment('INLINE_OCR_BUDGET') : 0"));
  });
}
