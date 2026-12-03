/// 命名输入门测试（2026-09-29）：只筛未名簇——幂等代价模型的核心断言。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/classify/naming_service.dart';

void main() {
  test('unnamedOnly：有名字的簇不进命名输入（名字不被覆盖、不重复花钱）', () {
    final clusters = {
      'c0001': ['p1', 'p2'],
      'c0002': ['p3'],
      'd0001': ['p4', 'p5'],
      's0001': ['p6'],
    };
    final named = {'c0002', 'd0001'};
    final out = unnamedOnly(clusters, named);
    expect(out.keys, ['c0001', 's0001']);
    expect(out['c0001'], ['p1', 'p2']);
  });

  test('全部已命名 → 空输入（管线命名段零调用）', () {
    final out = unnamedOnly({'c0001': ['p1']}, {'c0001'});
    expect(out, isEmpty);
  });
}
