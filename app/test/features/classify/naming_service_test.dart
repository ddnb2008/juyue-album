/// 命名路由单测（2026-09-28 B6）：enrich_fc tag 尺度（0.10-0.30）下
/// rank-top5 计票须能触发 L3；listing 须带上标签票数。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/features/classify/naming_service.dart';

void main() {
  PhotoTagRow tag(String pid, List<(String, double)> tags) => PhotoTagRow(
        photoId: pid,
        mainTag: 1, // 本组用例只验 tags/ocr/clusters 语义，mainTag 取任意 int
        subTags: const [],
        scores: const [],
        rawTags: [
          for (final (n, s) in tags) [n, s]
        ],
        quality: 0,
      );

  test('enrich 尺度一致标签 → L3(tag) 且 listing 带票数', () {
    final tags = {
      for (final p in ['p1', 'p2', 'p3'])
        p: tag(p, [('cat', 0.15), ('kitten', 0.12), ('no_humans', 0.3)]),
    };
    final svc = NamingService(
        tags: tags, ocr: const {}, clusters: {'c0001': ['p1', 'p2', 'p3']});
    final routes = svc.routeClusters();
    expect(routes.single.route, NamingRoute.tag);
    final listing = svc.buildListing(routes, NamingRoute.tag);
    expect(listing, contains('cat:3票'));
    expect(listing, contains('cat'));
  });

  test('标签互不重叠 → L4(vlm)', () {
    final tags = {
      'p1': tag('p1', [('cat', 0.15), ('sofa', 0.12)]),
      'p2': tag('p2', [('dog', 0.15), ('park', 0.12)]),
      'p3': tag('p3', [('bird', 0.15), ('sky', 0.12)]),
    };
    final svc = NamingService(
        tags: tags, ocr: const {}, clusters: {'c0002': ['p1', 'p2', 'p3']});
    expect(svc.routeClusters().single.route, NamingRoute.vlm);
  });

  test('OCR 密度中位 ≥4.5% → L2(ocr)（先于 tag 判）', () {
    final ocr = {
      for (final p in ['p1', 'p2', 'p3'])
        p: OcrRow(
            photoId: p,
            text: '课程表',
            density: 0.06,
            nBlocks: 3,
            status: 'done',
            source: 'enrich_fc'),
    };
    final svc = NamingService(
        tags: const {}, ocr: ocr, clusters: {'c0003': ['p1', 'p2', 'p3']});
    expect(svc.routeClusters().single.route, NamingRoute.ocr);
  });

  test('单张 → L1(single) 且 listing tag 非空', () {
    final tags = {'p1': tag('p1', [('blender', 0.18)])};
    final svc = NamingService(
        tags: tags, ocr: const {}, clusters: {'c0004': ['p1']});
    final routes = svc.routeClusters();
    expect(routes.single.route, NamingRoute.single);
    final listing = svc.buildListing(routes, NamingRoute.single);
    expect(listing, contains('blender'));
  });
}
