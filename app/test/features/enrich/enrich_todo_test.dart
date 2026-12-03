// juyue_album/test/features/enrich/enrich_todo_test.dart
/// enrich todo 判据测试（2026-09-19 换模后）：enrich = 纯 OCR 泳道——
/// 唯一判据是 ocr 行缺位（tag/vis 由 vectorize/tags 阶段自管）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart'
    show computeEnrichTodo;

PhotoMeta _p(String id, {String? thumb = 't.jpg'}) => PhotoMeta(
      id: id,
      path: 'p',
      sha256: 's',
      modality: MediaModality.photo,
      thumbPath: thumb,
    );

void main() {
  test('缺 ocr 行 → 入 todo；有行 → 不入', () {
    final todo = computeEnrichTodo(
      metas: [_p('a'), _p('b')],
      ocrDone: {'a'},
    );
    expect(todo.map((m) => m.id), ['b']);
  });

  test('无缩略图 → 排除', () {
    final todo = computeEnrichTodo(
      metas: [_p('a', thumb: null)],
      ocrDone: const {},
    );
    expect(todo, isEmpty);
  });

  test('空库/全完成 → 空', () {
    expect(computeEnrichTodo(metas: const [], ocrDone: const {}), isEmpty);
    expect(
        computeEnrichTodo(metas: [_p('a')], ocrDone: {'a'}), isEmpty);
  });

  test('order preservation: newest-first metas → newest-first todo (A1 2026-10-23)', () {
    // computeEnrichTodo is a pure filter, so it must preserve input order.
    // If caller passes newest-first metas, todo must also be newest-first.
    final t1 = DateTime.parse('2024-01-01 00:00:00Z');
    final t2 = DateTime.parse('2024-06-15 00:00:00Z');
    final t3 = DateTime.parse('2024-12-31 00:00:00Z');

    final metas = [
      PhotoMeta(id: 'a', path: 'p', sha256: 's', modality: MediaModality.photo, thumbPath: 't', exifTime: t3),
      PhotoMeta(id: 'b', path: 'p', sha256: 's', modality: MediaModality.photo, thumbPath: 't', exifTime: t2),
      PhotoMeta(id: 'c', path: 'p', sha256: 's', modality: MediaModality.photo, thumbPath: 't', exifTime: t1),
    ];

    final todo = computeEnrichTodo(metas: metas, ocrDone: const {});
    // Order preserved: a (newest), b, c (oldest)
    expect(todo.map((m) => m.id), ['a', 'b', 'c']);
  });
}