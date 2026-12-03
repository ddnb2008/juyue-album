// juyue_album/test/domain/tag_taxonomy_test.dart
/// 8 锚词汇表测试（2026-09-18 去「废片」措辞）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/domain/tag_taxonomy.dart' show kMainTagNames;

void main() {
  test('8 锚词汇表：第 8 类为「其他」', () {
    expect(kMainTagNames.length, 8);
    expect(kMainTagNames[7], '其他');
    expect(kMainTagNames[6], '风景建筑');
    expect(kMainTagNames[0], '截图录屏');
  });
}