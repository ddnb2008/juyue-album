import 'dart:io';

import 'package:dart_jieba/dart_jieba.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

const _assetDictPath = 'assets/jieba/dict.dgz';

Future<OcrTextSegmenter> prepareTextSegmenter() async {
  final dir = await getApplicationSupportDirectory();
  final dictFile = File('${dir.path}/jieba/dict.dgz');
  if (!dictFile.existsSync()) {
    final data = await rootBundle.load(_assetDictPath);
    await dictFile.parent.create(recursive: true);
    await dictFile.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
  }

  final jieba = JiebaSegmenter();
  jieba.initializeSync(dictPath: dictFile.path);
  return _JiebaOcrTextSegmenter(jieba);
}

abstract class OcrTextSegmenter {
  List<String> cut(String text);
}

class _JiebaOcrTextSegmenter implements OcrTextSegmenter {
  const _JiebaOcrTextSegmenter(this._jieba);

  final JiebaSegmenter _jieba;

  @override
  List<String> cut(String text) {
    return _jieba
        .cut(text)
        .map((word) => word.trim())
        .where((word) => word.isNotEmpty)
        .toList(growable: false);
  }
}
