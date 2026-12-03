/// P1-12: 全零分组（缩略图全缺）不合并测试。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/dedup/dedup_pre.dart';

void main() {
  group('P1-12: 全零分组跳过', () {
    test('stage1Merge 全零分组跳过，不生成 skip 映射', () {
      // 双哈希距离均为 0（满足阈值 dhashMax=4, phashMax=6）会配对成组
      // 但 lapVar 全 0（缩略图全缺）→ 组不可靠应跳过
      final result = stage1Merge(PreDedupInput(
        ids: ['p1', 'p2'],
        dhashes: [0x0F0F, 0x0F0F], // dHash 相同，距离=0
        phashes: [0x1234, 0x1234], // pHash 相同，距离=0
        thumbPaths: {}, // 缩略图全缺，lapVar 全 0
        dhashMax: 4,
        phashMax: 6,
      ));
      // 双哈希配对成功会生成组，但 lapVar 全 0 → 不生成 skip
      expect(result.groups, isEmpty);
      expect(result.skip, isEmpty);
    });
  });
}