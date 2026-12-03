/// 簇级大类终审测试（决策收敛 B，2026-09-23）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/cluster_arbiter.dart';
import 'package:juyue_album/features/events/category_rules.dart';

void main() {
  group('arbiterMainTag', () {
    test('文字域 modality 多数优先：document 占多 → 1（拍的文档簇终审归位）', () {
      expect(
        arbiterMainTag(
          tagCounts: {7: 2},
          repTag: null,
          modalityCounts: {'document': 3, 'photo': 1},
        ),
        1,
      );
    });

    test('文字域 modality 多数优先：screenshot 占多 → 0', () {
      expect(
        arbiterMainTag(
          tagCounts: {0: 5},
          repTag: 0,
          modalityCounts: {'screenshot': 8, 'photo': 2},
        ),
        0,
      );
    });

    test('照片域 tag 多数：tag7 错标多但 rep=5 加权翻盘（人物簇病例）', () {
      // 成员 {7:5, 5:3} + rep(5)×2 → {7:5, 5:5} 平票 → rep 方胜。
      expect(
        arbiterMainTag(
          tagCounts: {7: 5, 5: 3},
          repTag: 5,
          modalityCounts: {'photo': 8},
        ),
        5,
      );
    });

    test('照片域无加权干扰：多数明确时 rep 不越权', () {
      // {6:6, 5:2} + rep(5)×2 → {6:6, 5:4} → 6 胜。
      expect(
        arbiterMainTag(
          tagCounts: {6: 6, 5: 2},
          repTag: 5,
          modalityCounts: {'photo': 8},
        ),
        6,
      );
    });

    test('无 tag 无 rep → -1（未分类，不发明证据）', () {
      expect(
        arbiterMainTag(
          tagCounts: {},
          repTag: null,
          modalityCounts: {'photo': 4},
        ),
        -1,
      );
    });

    test('modality 信息缺失（空 map）→ 走 tag 多数', () {
      expect(
        arbiterMainTag(
          tagCounts: {3: 4},
          repTag: null,
          modalityCounts: {},
        ),
        3,
      );
    });
  });

  group('categoryOfMainTag', () {
    test('8→11 映射', () {
      expect(categoryOfMainTag(0), '截图');
      expect(categoryOfMainTag(1), '文档');
      expect(categoryOfMainTag(2), '截图'); // 梗图同文字豁免域
      expect(categoryOfMainTag(3), '美食');
      expect(categoryOfMainTag(4), '宠物');
      expect(categoryOfMainTag(5), '人物');
      expect(categoryOfMainTag(6), '风景');
    });

    test('7（其他）与 -1（未分类）不信任 → null', () {
      expect(categoryOfMainTag(7), isNull);
      expect(categoryOfMainTag(-1), isNull);
    });
  });
}
