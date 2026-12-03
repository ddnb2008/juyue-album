/// 段画像测试（v3 段容器/簇条目，2026-09-25）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/events/segment_profile.dart';

void main() {
  test('条目=≥2张的簇，按张数降序，label=簇名兜底tag大类', () {
    final themes = segmentThemes(
      memberPids: ['a1', 'a2', 'a3', 'b1', 'b2', 'c1'],
      clusterOf: (p) => p.startsWith('a') ? 'ca' : (p.startsWith('b') ? 'cb' : 'cc'),
      tagOf: {'a1': 4, 'a2': 4, 'a3': 4, 'b1': 5, 'b2': 5, 'c1': 6},
      clusterNames: {'ca': null, 'cb': '耳机特写'}, // ca 无名→tag大类"宠物"
    );
    expect(themes.length, 2); // cc 单张不成条目
    expect(themes.first.clusterId, 'ca');
    expect(themes.first.count, 3);
    expect(themes.first.photoIds, ['a1', 'a2', 'a3']);
    expect(themes.first.label, '宠物'); // 簇名null→tag4=宠物兜底
    expect(themes.last.label, '耳机特写');
    expect(isMultiTheme(themes), isTrue);
  });

  test('单条目段 isMultiTheme=false（青岛细分簇也多条目——但语义统一，仍展示分行）', () {
    final themes = segmentThemes(
      memberPids: ['a1', 'a2'],
      clusterOf: (_) => 'ca', tagOf: {'a1': 6, 'a2': 6}, clusterNames: {},
    );
    expect(themes.length, 1);
    expect(isMultiTheme(themes), isFalse);
  });

  test('无条目段（全散图）空列表', () {
    final themes = segmentThemes(
      memberPids: ['a1', 'b1', 'c1', 'd1'],
      clusterOf: (p) => 'c$p', tagOf: {}, clusterNames: {},
    );
    expect(themes, isEmpty);
  });

  test('日期标签：同日/跨日/跨月', () {
    int d(int day) => DateTime(2026, 6, day).millisecondsSinceEpoch;
    expect(dateLabelOf(d(22), d(22)), '6月22日'); // 同日
    expect(dateLabelOf(d(15), d(17)), '6月15日-17日'); // 跨日（同月）
    expect(dateLabelOf(DateTime(2026, 6, 30).millisecondsSinceEpoch,
        DateTime(2026, 7, 2).millisecondsSinceEpoch), '6月30日~7月2日'); // 跨月
  });
}
