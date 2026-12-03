Future<OcrTextSegmenter> prepareTextSegmenter() async {
  return const _NoopOcrTextSegmenter();
}

abstract class OcrTextSegmenter {
  List<String> cut(String text);
}

class _NoopOcrTextSegmenter implements OcrTextSegmenter {
  const _NoopOcrTextSegmenter();

  @override
  List<String> cut(String text) {
    final trimmed = text.trim();
    return trimmed.isEmpty ? const [] : [trimmed];
  }
}
