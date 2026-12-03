/// M5 去重分组纯函数单测（并查集口径与 P0 dedup_scan 一致）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/dedup/dedup_service.dart';

void main() {
  test('链式对聚成一组', () {
    final g = groupByPairs([('a', 'b'), ('b', 'c')]);
    expect(g, [
      ['a', 'b', 'c']
    ]);
  });

  test('不相连的对分开两组', () {
    final g = groupByPairs([('a', 'b'), ('c', 'd')]);
    expect(g.length, 2);
    expect(g, containsAll([
      ['a', 'b'],
      ['c', 'd']
    ]));
  });

  test('空输入与单点不产出组', () {
    expect(groupByPairs(const []), isEmpty);
  });

  group('DedupInput 阈值断言', () {
    test('默认 cosThreshold == 0.94（WeMM 标定值）', () {
      const input = DedupInput(
        ids: [],
        phashes: [],
        vecIds: [],
        vecs: [],
        thumbPaths: {},
      );
      expect(input.cosThreshold, 0.94);
      expect(input.hamThreshold, 6);
    });

    test('cosThreshold 越界抛 AssertionError（debug 模式）', () {
      expect(
        () => DedupInput(
          ids: [],
          phashes: [],
          vecIds: [],
          vecs: [],
          thumbPaths: {},
          cosThreshold: 0.0,
        ),
        throwsA(isA<AssertionError>()),
      );
    });
  });
}
