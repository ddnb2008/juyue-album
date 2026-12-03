/// 分类页第三版分组纯函数（2026-09-29）：cluster 行 + 成员 + 缩略图 →
/// 三域分节视图模型（生活 c / 资料 d / 屏幕 s）。主列表只收 ≥2 张簇
/// （top-K 切口并列不拆），单张组进「其他 N 组」折叠节；
/// 节内张数降序；thumbs rep 优先 + dedup 行内折叠（≤4）。
/// 判定层零改动——本层只读 photo_cluster/cluster/photo_meta/photo_tag 派生。
library;

import '../../core/db/app_database.dart' show AppDatabase;
import '../../core/db/cluster_dao.dart';
import 'cluster_label.dart';

class ClassifyEntry {
  const ClassifyEntry({
    required this.clusterId,
    required this.label,
    required this.count,
    required this.memberIds,
    required this.thumbs,
  });

  final String clusterId;
  final String label;
  final int count;
  final List<String> memberIds; // 全量（sheet 用）
  final List<({String path, String pid, int count})> thumbs; // 折叠后 ≤4
}

class ClassifySection {
  const ClassifySection({required this.title, required this.entries, this.isOther = false});

  final String title;
  final List<ClassifyEntry> entries;
  final bool isOther;
}

const _domainTitles = {'c': '生活', 'd': '资料', 's': '屏幕'};

const int kClassifyTopK = 80;

List<ClassifySection> buildClassifySections({
  required List<ClusterRow> clusters,
  required Map<String, List<String>> membersOf,
  required Map<String, String> thumbOf,
  required Map<String, int> tagOf,
  required Map<String, String> repOf,
  Map<String, String> skipMap = const {},
  Map<String, List<String>> groupsByKeep = const {},
  int topK = kClassifyTopK,
}) {
  // Split into eligible (≥2 members) and others (single-photo clusters)
  final eligible = <ClassifyEntry>[];
  final others = <ClassifyEntry>[];
  for (final c in clusters) {
    final pids = membersOf[c.clusterId] ?? const [];
    final entry = ClassifyEntry(
      clusterId: c.clusterId,
      label: clusterLabel(c.name, pids, tagOf),
      count: pids.length,
      memberIds: pids,
      thumbs: _foldThumbs(pids, c.clusterId, thumbOf, repOf, skipMap, groupsByKeep),
    );
    if (pids.length < 2) {
      others.add(entry);
    } else {
      eligible.add(entry);
    }
  }
  // Sort eligible globally by count DESC, clusterId ASC
  eligible.sort((a, b) {
    final byN = b.count.compareTo(a.count);
    return byN != 0 ? byN : a.clusterId.compareTo(b.clusterId);
  });
  // Apply top-K cutoff (ties not split)
  final mainEntries = <ClassifyEntry>[];
  if (eligible.length > topK) {
    final cutoff = eligible[topK - 1].count;
    for (final e in eligible) {
      if (e.count >= cutoff) {
        mainEntries.add(e);
      } else {
        others.add(e);
      }
    }
  } else {
    mainEntries.addAll(eligible);
  }
  // Sort others by same comparator
  others.sort((a, b) {
    final byN = b.count.compareTo(a.count);
    return byN != 0 ? byN : a.clusterId.compareTo(b.clusterId);
  });
  // Distribute main entries into domain sections
  final out = <ClassifySection>[];
  for (final prefix in const ['c', 'd', 's']) {
    final sectionEntries = mainEntries.where((e) => e.clusterId.startsWith(prefix)).toList();
    if (sectionEntries.isEmpty) continue;
    out.add(ClassifySection(title: _domainTitles[prefix]!, entries: sectionEntries));
  }
  // Append "其他" section if non-empty
  if (others.isNotEmpty) {
    out.add(ClassifySection(title: '其他 ${others.length} 组', entries: others, isOther: true));
  }
  return out;
}

/// 缩略图条：rep 优先 + 成员原序，行内 dedup 折叠（成员仅当 keep 也在
/// 本簇成员内才折叠；keep 不在则成员普通显示），缺 thumb 滤除，取 ≤4。
List<({String path, String pid, int count})> _foldThumbs(
  List<String> pids,
  String cid,
  Map<String, String> thumbOf,
  Map<String, String> repOf,
  Map<String, String> skipMap,
  Map<String, List<String>> groupsByKeep,
) {
  final rep = repOf[cid];
  final ordered = <String>[
    if (rep != null && pids.contains(rep)) rep,
    for (final p in pids)
      if (p != rep) p,
  ];
  final idSet = pids.toSet();
  final shown = <String>[
    for (final p in ordered)
      if (!skipMap.containsKey(p) || !idSet.contains(skipMap[p]!)) p,
  ];
  return [
    for (final p in shown.take(4))
      if (thumbOf[p] != null)
        (
          path: thumbOf[p]!,
          pid: p,
          count: 1 + (groupsByKeep[p]?.length ?? 0),
        ),
  ];
}

/// 人物横滑栏卡片数据（2026-10-18）。
class PersonCardData {
  const PersonCardData({
    required this.id,
    required this.name,
    required this.photoIds,
    this.coverPath,
  });
  final String id;
  final String? name;
  final List<String> photoIds;
  final String? coverPath;
}

/// 人物卡加载（classify_page.peopleProvider 与 people_page.allPeopleProvider
/// 同 walk 的收敛点）：displayPersons 展示过滤（存活+≥2 张+正脸）→ 逐人拉
/// photoIds 与 cover 对齐裁片路径；limit 非 null 时循环头满额检查即 break
/// （peopleProvider 传 12，与原横滑栏 cap 语义逐字节同）。
List<PersonCardData> loadPersonCards(AppDatabase db, {int? limit}) {
  final out = <PersonCardData>[];
  for (final p in db.faceDao.displayPersons()) {
    if (limit != null && out.length >= limit) break;
    final ids = db.faceDao.photoIdsOfPerson(p.id);
    final cover = p.coverFaceId == null
        ? null
        : db.faceDao.faceById(p.coverFaceId!).alignedPath;
    out.add(PersonCardData(
      id: p.id,
      name: p.name,
      photoIds: ids.toList(),
      coverPath: cover,
    ));
  }
  return out;
}
