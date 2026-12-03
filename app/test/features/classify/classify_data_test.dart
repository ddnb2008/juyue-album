/// 分类页第三版分组纯函数测试（2026-09-29）：节序/张数门/降序/标签兜底/
/// dedup 折叠。全部合成数据（no-hardcoding）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:juyue_album/features/classify/classify_data.dart';
import 'package:juyue_album/features/classify/cluster_label.dart';

ClusterRow _c(String cid, String? name, int size) =>
    ClusterRow(clusterId: cid, name: name, size: size, named: name == null ? 0 : 1);

void main() {
  group('clusterLabel（name ?? tag 多数 ?? 其他）', () {
    test('有名取簇名；无名取多数 tag 名；无 tag 取其他', () {
      expect(clusterLabel('海边风光', ['a'], {'a': 6}), '海边风光');
      expect(clusterLabel(null, ['a', 'b'], {'a': 4, 'b': 4}), '宠物'); // 并列取先出现
      // 原计划用例 {'a':4,'b':5} 为 1-1 并列（口径=先出现→'宠物'），与期望
      // '人物' 矛盾（plan 内嵌用例笔误，见 task-1-report）；改为 b×2 严格
      // 多数，保留本用例原意：index 5 → '人物' 映射 + 多数票口径。
      expect(clusterLabel(null, ['a', 'b', 'b'], {'a': 4, 'b': 5}), '人物');
      expect(clusterLabel(null, ['a'], {}), '其他');
      expect(clusterLabel('', ['a'], {}), '其他'); // 空串等同未名
    });
  });

  group('buildClassifySections（三域分节）', () {
    test('节序 生活/资料/屏幕；张数门 ≥2；降序；空节不产出', () {
      final sections = buildClassifySections(
        clusters: [
          _c('c0001', '猫', 3),
          _c('c0002', null, 5),
          _c('c0003', '独苗', 1), // 单张 → 进其他
          _c('d0001', '招生计划', 4),
          _c('s0001', '聊天截图', 2),
        ],
        membersOf: {
          'c0001': ['p1', 'p2', 'p3'],
          'c0002': ['p4', 'p5', 'p6', 'p7', 'p8'],
          'c0003': ['p9'],
          'd0001': ['p10', 'p11', 'p12', 'p13'],
          's0001': ['p14', 'p15'],
        },
        thumbOf: {for (var i = 1; i <= 15; i++) 'p$i': 'thumbs/p$i.jpg'},
        tagOf: {'p4': 4, 'p5': 4, 'p6': 4, 'p7': 4, 'p8': 4}, // c0002 未名 → 宠物
        repOf: {'c0001': 'p1', 'c0002': 'p5', 'd0001': 'p10', 's0001': 'p14'},
      );
      expect(sections.map((s) => s.title), ['生活', '资料', '屏幕', '其他 1 组']);
      expect(sections[0].entries.map((e) => e.clusterId), ['c0002', 'c0001']); // 5 > 3
      expect(sections[0].entries[0].label, '宠物'); // tag 兜底
      expect(sections[0].entries[0].count, 5);
      expect(sections[1].entries.single.clusterId, 'd0001');
      expect(sections[2].entries.single.label, '聊天截图');
      expect(sections[3].isOther, true);
      expect(sections[3].entries.single.clusterId, 'c0003');
    });

    test('thumbs：rep 优先、≤4、缺 thumb 滤除、dedup 行内折叠带组计数', () {
      final sections = buildClassifySections(
        clusters: [_c('c0001', '组', 4)],
        membersOf: {
          'c0001': ['p1', 'p2', 'p3', 'p4'],
        },
        thumbOf: {'p1': 't1.jpg', 'p2': 't2.jpg', 'p3': 't3.jpg'}, // p4 无 thumb
        tagOf: {},
        repOf: {'c0001': 'p3'},
        skipMap: {'p2': 'p1'}, // p2 被 p1 折叠（keep=p1 在簇内）
        groupsByKeep: {'p1': ['p2']},
      );
      final e = sections.single.entries.single;
      expect(e.thumbs.map((t) => t.pid), ['p3', 'p1']); // rep 先，p2 折叠掉
      expect(e.thumbs.first.count, 1);
      expect(e.thumbs[1].count, 2); // p1 = keep，组计数 1+1
      expect(e.memberIds.length, 4); // 成员全量口径（sheet 用）
    });

    test('keep 不在本簇成员内时不折叠（跨簇保守）', () {
      final sections = buildClassifySections(
        clusters: [_c('c0001', '组', 2)],
        membersOf: {
          'c0001': ['p1', 'p2'],
        },
        thumbOf: {'p1': 't1.jpg', 'p2': 't2.jpg'},
        tagOf: {},
        repOf: {'c0001': 'p1'},
        skipMap: {'p2': 'pX'}, // keep 不在簇内
        groupsByKeep: {'pX': ['p2']},
      );
      expect(sections.single.entries.single.thumbs.map((t) => t.pid), ['p1', 'p2']);
    });
  });

  group('buildClassifySections（top-K + 其他桶）', () {
    test('100 组跨 3 域 → 主列表前约 80、其他=剩余+单张数、isOther=true', () {
      // 构造 100 个 ≥2 成员的组 + 5 个单张
      // c: 50,49,...,11 (40 个)
      // d: 50,49,...,16 (35 个)
      // s: 50,49,...,26 (25 个)
      // 排序后 position 79 = size 23 → cutoff=23 → 主列表 81 个
      final clusters = <ClusterRow>[
        for (var i = 0; i < 40; i++) _c('c${i.toString().padLeft(4, '0')}', null, 50 - i),
        for (var i = 0; i < 35; i++) _c('d${i.toString().padLeft(4, '0')}', null, 50 - i),
        for (var i = 0; i < 25; i++) _c('s${i.toString().padLeft(4, '0')}', null, 50 - i),
        _c('c9999', null, 1), // 单张
        _c('d9998', null, 1),
        _c('s9997', null, 1),
        _c('c9996', null, 1),
        _c('d9995', null, 1),
      ];
      final membersOf = <String, List<String>>{
        for (final c in clusters)
          c.clusterId: [for (var i = 0; i < c.size; i++) '${c.clusterId}_p$i'],
      };
      final thumbOf = <String, String>{
        for (final entry in membersOf.entries)
          for (final pid in entry.value) pid: 'thumb_$pid.jpg',
      };
      final sections = buildClassifySections(
        clusters: clusters,
        membersOf: membersOf,
        thumbOf: thumbOf,
        tagOf: {},
        repOf: {},
      );
      // 主列表 = 81 个（cutoff=23，并列不拆）
      final mainSections = sections.where((s) => !s.isOther).toList();
      final mainEntries = mainSections.expand((s) => s.entries).toList();
      expect(mainEntries.length, 81);
      // 其他节 = 19 个 eligible 剩余 + 5 个单张 = 24
      final otherSection = sections.firstWhere((s) => s.isOther);
      expect(otherSection.title, '其他 24 组');
      expect(otherSection.entries.length, 24);
      expect(otherSection.isOther, true);
    });

    test('并列不拆：90 组 size=2 → cutoff=2、90 组全进主列表', () {
      final clusters = <ClusterRow>[
        for (var i = 0; i < 90; i++) _c('c${i.toString().padLeft(4, '0')}', null, 2),
      ];
      final membersOf = <String, List<String>>{
        for (final c in clusters) c.clusterId: ['${c.clusterId}_p0', '${c.clusterId}_p1'],
      };
      final thumbOf = <String, String>{
        for (final entry in membersOf.entries)
          for (final pid in entry.value) pid: 'thumb_$pid.jpg',
      };
      final sections = buildClassifySections(
        clusters: clusters,
        membersOf: membersOf,
        thumbOf: thumbOf,
        tagOf: {},
        repOf: {},
      );
      // 90 > 80，但所有 size=2 并列 → 全进主列表（不截）
      final mainSections = sections.where((s) => !s.isOther).toList();
      final mainEntries = mainSections.expand((s) => s.entries).toList();
      expect(mainEntries.length, 90);
      // 无其他节
      expect(sections.any((s) => s.isOther), false);
    });

    test('K ≥ 总数 → 全进主列表；单张存在 → 其他节仍出现且只含单张', () {
      final clusters = <ClusterRow>[
        _c('c0001', null, 5),
        _c('c0002', null, 3),
        _c('c0003', null, 1), // 单张
      ];
      final membersOf = <String, List<String>>{
        'c0001': ['p1', 'p2', 'p3', 'p4', 'p5'],
        'c0002': ['p6', 'p7', 'p8'],
        'c0003': ['p9'],
      };
      final thumbOf = <String, String>{
        for (var i = 1; i <= 9; i++) 'p$i': 'thumb_p$i.jpg',
      };
      final sections = buildClassifySections(
        clusters: clusters,
        membersOf: membersOf,
        thumbOf: thumbOf,
        tagOf: {},
        repOf: {},
        topK: 100, // K ≥ 总数
      );
      final mainSections = sections.where((s) => !s.isOther).toList();
      final mainEntries = mainSections.expand((s) => s.entries).toList();
      expect(mainEntries.length, 2); // c0001 + c0002
      // 其他节 = 1 个单张
      final otherSection = sections.firstWhere((s) => s.isOther);
      expect(otherSection.title, '其他 1 组');
      expect(otherSection.entries.length, 1);
      expect(otherSection.entries.single.clusterId, 'c0003');
    });

    test('无单张且 eligible≤K → 无其他节', () {
      final clusters = <ClusterRow>[
        _c('c0001', null, 5),
        _c('c0002', null, 3),
      ];
      final membersOf = <String, List<String>>{
        'c0001': ['p1', 'p2', 'p3', 'p4', 'p5'],
        'c0002': ['p6', 'p7', 'p8'],
      };
      final thumbOf = <String, String>{
        for (var i = 1; i <= 8; i++) 'p$i': 'thumb_p$i.jpg',
      };
      final sections = buildClassifySections(
        clusters: clusters,
        membersOf: membersOf,
        thumbOf: thumbOf,
        tagOf: {},
        repOf: {},
      );
      expect(sections.any((s) => s.isOther), false);
    });

    test('单域为空 → 该域节不出现（既有语义回归）', () {
      final clusters = <ClusterRow>[
        _c('c0001', null, 3),
        // d 域空
        _c('s0001', null, 2),
      ];
      final membersOf = <String, List<String>>{
        'c0001': ['p1', 'p2', 'p3'],
        's0001': ['p4', 'p5'],
      };
      final thumbOf = <String, String>{
        for (var i = 1; i <= 5; i++) 'p$i': 'thumb_p$i.jpg',
      };
      final sections = buildClassifySections(
        clusters: clusters,
        membersOf: membersOf,
        thumbOf: thumbOf,
        tagOf: {},
        repOf: {},
      );
      expect(sections.map((s) => s.title), ['生活', '屏幕']);
    });
  });
}
