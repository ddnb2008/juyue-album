/// enrich 请求 URL 回归防线：emb_ocr=1 且 emb_vis=1（2026-09-23 视觉泳道重开）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart' show enrichUri;

void main() {
  test('enrichURL：emb_ocr=1（OCR 泳道）且 emb_vis=1（视觉泳道已重开）', () {
    final uri = enrichUri('https://x/api/v1/enrich', 1280, 720);
    expect(uri.queryParameters['emb_ocr'], '1');
    expect(uri.queryParameters['emb_vis'], '1');
    expect(uri.queryParameters['w'], '1280');
    expect(uri.queryParameters['h'], '720');
  });
}
