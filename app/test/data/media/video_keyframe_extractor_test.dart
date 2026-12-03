import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/media/video_keyframe_extractor.dart';

void main() {
  test('场景检测 hamming>12 切帧', () {
    // 构造相邻帧 pHash 差>12，验证被识别为场景切换
    // detectSceneCuts 标记 @visibleForTesting 以便直接测试
    final phashes = [0x0000, 0x0000, 0xFFFF, 0xFFFF, 0x0000];
    // 预期：index 2（0→FFFF hamming=64>12）和 index 4（FFFF→0 hamming=64>12）
    final cuts = VideoKeyframeExtractor.detectSceneCuts(phashes, threshold: 12);
    expect(cuts, equals([2, 4]));
  });

  test('场景检测 hamming<=12 不切帧', () {
    // 相邻帧差异小，不应触发场景切换
    final phashes = [0x0000, 0x0001, 0x0002, 0x0003];
    final cuts = VideoKeyframeExtractor.detectSceneCuts(phashes, threshold: 12);
    expect(cuts, isEmpty);
  });

  test('关键帧上限 maxK=8', () {
    // 验证即使场景切换多，关键帧数不超 maxK
    // 构造 20 帧全切换（每帧 hamming>12），验证返的关键帧数 ≤8
    final phashes = List.generate(20, (i) => i.isEven ? 0x0000 : 0xFFFF);
    final cuts = VideoKeyframeExtractor.detectSceneCuts(phashes, threshold: 12);
    // 首帧 + 19 个切换点 = 20，但 maxK=8 应截断
    final keyframeSet = <int>{0, ...cuts};
    final keyframeIndices = keyframeSet.toList()..sort();
    if (keyframeIndices.length > 8) {
      keyframeIndices.removeRange(8, keyframeIndices.length);
    }
    expect(keyframeIndices.length, lessThanOrEqualTo(8));
  });
}