/// S5 B2 旅行判定 v2（2026-09-24 反例迭代定稿，纯本地 0 API）。
///
/// v2 规则（python 全库验证：19 段中唯一命中青岛 07-15~17）：
/// **活跃日 ≥ minActiveDays 且 每活跃日 ≥ minPerDayPhotos 张 且
/// 风景建筑 tag 占比 ≥ minScenicPct → 旅行**。逐段独立判定（段=事件
/// 模型下不再跨段成团），过的段单独成 TravelGroup。
///
/// 用户心智依据：旅行 = 跨天连续体验 + 整日拍摄强度 + 风景主题。
///
/// v1 六门槛退役（gapHours 链式成团 / spanHours / minEvents / minCats /
/// minOutdoor / minScenery / minPhotos / longTermMonths）：2025-1121
/// 生日段混入路径——"其他"类目凑多样性 + 日历跨度碎片 + 街景计数松。
///
/// 自攻反例边界：一日游（activeDays=1）被拒——接受，本产品口径旅行
/// 需跨天；人物为主跟团游（scenicPct<50）可能误拒——调参点 minScenicPct。
library;

class TravelCandidate {
  const TravelCandidate({
    required this.eventKey,
    required this.clusterId,
    required this.category,
    required this.name,
    required this.n,
    required this.start,
    required this.end,
    required this.activeDays,
    required this.minDayPhotos,
    required this.scenicPct,
  });

  final String eventKey;
  final String clusterId;
  final String category;
  final String name;
  final int n;
  final DateTime start;
  final DateTime end;

  /// 段内活跃日数（当天 ≥ eventMinDayPhotos 张的天）。
  final int activeDays;

  /// 最弱活跃日张数。
  final int minDayPhotos;

  /// 风景建筑 tag（mainTag=6）成员占比 0-100。
  final int scenicPct;
}

class TravelGroup {
  const TravelGroup({
    required this.members,
    required this.name,
  });

  final List<TravelCandidate> members;
  final String name;

  int get photos => members.fold(0, (a, m) => a + m.n);
  DateTime get start => members.first.start;
  DateTime get end => members.last.end;
  double get spanHours => end.difference(start).inMinutes / 60.0;
}

class TravelParams {
  const TravelParams({
    this.minActiveDays = 2,
    this.minPerDayPhotos = 8,
    this.minScenicPct = 50,
  });

  final int minActiveDays;
  final int minPerDayPhotos;
  final int minScenicPct;
}

/// 纯函数（单测锚点）：段过滤器，逐段判三门槛，过的单段成旅行组。
List<TravelGroup> aggregateTravels(
  List<TravelCandidate> events, {
  TravelParams p = const TravelParams(),
}) {
  final travels = <TravelGroup>[];
  for (final e in events) {
    if (e.activeDays >= p.minActiveDays &&
        e.minDayPhotos >= p.minPerDayPhotos &&
        e.scenicPct >= p.minScenicPct) {
      final s = e.start;
      final mmdd =
          '${s.month.toString().padLeft(2, '0')}${s.day.toString().padLeft(2, '0')}';
      travels.add(TravelGroup(members: [e], name: '${s.year}-$mmdd ${e.name}'));
    }
  }
  return travels;
}
