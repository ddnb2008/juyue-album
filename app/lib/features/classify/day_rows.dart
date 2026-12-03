/// 相册「按事件」视图分组（纯函数，单测锚点）：月 → 天 → 行，
/// 行 = 同簇当天切片（≥2 张成行），其余并入当天一条散图行；
/// 传入 vecOfPhoto 时行改按天低阈聚类（option e，2026-11-15）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../../domain/photo_meta.dart';
import '../../ui/widgets/month_group.dart' show MonthSection;

/// 按天低阈聚类阈值（R2-1 option e，2026-11-15 控制器裁定）：leader 质心分配。
/// 0.45 定档依据 event-row-analysis/report.md §7——内聚中位 0.462 /
/// 大簇<50% 天数占比 0.518 / pair share 0.153（远低于 0.30 过合警戒线；
/// 0.50 档为 0.400/0.612/1158）。预登记回退：设备 QC 过合 ≥2 天 → 改 0.50。
const double dayClusterThreshold = 0.45;

/// 一行：同簇当天切片；clusterId 为 null = 散图行（当天不成簇的杂项）。
class DayRow {
  DayRow({required this.clusterId, required this.photos});

  final String? clusterId;
  final List<PhotoMeta> photos;
}

/// 一天的行集：簇行按行内最新照片新→旧在前，散图行垫底。
class DaySection {
  const DaySection({required this.dayLabel, required this.rows, this.photoCount = 0});

  /// 'M月d日 周X'（本地日期，与相册页时间口径一致）。
  final String dayLabel;
  final List<DayRow> rows;
  final int photoCount; // 行内照片总数缓存
}

const _weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

/// 日头标签：M月d日 周X。
String dayLabel(DateTime t) =>
    '${t.month}月${t.day}日 ${_weekdays[t.weekday - 1]}';

/// 按天分行（2026-10-01 真机验收后改拍板：行 = 簇当天切片）。
///
/// - 全局新→旧；无时间照片落「未知时间」月/天垫底；
/// - 当天同簇 ≥2 张 → 一行（时间上被其他簇隔开不拆行），行序按行内最新照片；
/// - 其余（无簇归属 / 当天只有 1 张的簇切片）并入当天一条散图行，垫底；
///   UI 不分图大小，散图行图间距比簇行宽以体现松散（见 _RowStrip）；
/// - 簇归属来自 photo_cluster 表快照；增量照片在下次聚类重建前落散图行。
/// - [vecOfPhoto] 非空时（option e 按天低阈聚类行）：每个有时间的日桶独立跑
///   leader 低阈聚类（真余弦最大且 ≥ [dayClusterThreshold] 入组、质心=成员
///   运行均值），≥2 张组一行（合成 id `d#<天>#<seq>`，非真簇 id）；单张组/
///   无向量/维度不符（对桶内众数维度）并入当天散图行；「未知时间」桶恒走
///   簇切片路径（无「天」可聚）。null/空 → 旧簇切片路径行为不变。
List<MonthSection<DaySection>> buildDayRows(
    List<PhotoMeta> photos, Map<String, String> clusterOfPhoto,
    {Map<String, Float32List>? vecOfPhoto}) {
  final sorted = [...photos]..sort((a, b) {
      final ta = a.exifTime, tb = b.exifTime;
      if (ta == null && tb == null) return a.id.compareTo(b.id);
      if (ta == null) return 1;
      if (tb == null) return -1;
      return tb.compareTo(ta);
    });
  final monthOf = <String, Map<String, List<PhotoMeta>>>{};
  for (final p in sorted) {
    final t = p.exifTime;
    final mk = t == null
        ? '未知时间'
        : '${t.year}年${t.month.toString().padLeft(2, '0')}月';
    final dk = t == null ? '未知时间' : dayLabel(t);
    monthOf.putIfAbsent(mk, () => {}).putIfAbsent(dk, () => []).add(p);
  }
  return [
    for (final m in monthOf.entries)
      MonthSection(m.key, [
        for (final d in m.value.entries)
          _rowsOfDay(d.key, d.value, clusterOfPhoto, vecOfPhoto),
      ]),
  ];
}

/// 单日分行：同簇桶（保插入序 = 新→旧），≥2 张的簇各一行，
/// 剩余照片按原序汇成一条散图行（无散图则不加）。
/// vecOfPhoto 非空且非「未知时间」桶 → 走 [_rowsOfDayVec]（option e）。
DaySection _rowsOfDay(String label, List<PhotoMeta> photos,
    Map<String, String> clusterOfPhoto,
    Map<String, Float32List>? vecOfPhoto) {
  if (vecOfPhoto != null && vecOfPhoto.isNotEmpty && label != '未知时间') {
    return _rowsOfDayVec(label, photos, vecOfPhoto);
  }
  final byCluster = <String, List<PhotoMeta>>{};
  for (final p in photos) {
    final cid = clusterOfPhoto[p.id];
    if (cid != null) byCluster.putIfAbsent(cid, () => []).add(p);
  }
  final rows = <DayRow>[
    for (final e in byCluster.entries)
      if (e.value.length >= 2) DayRow(clusterId: e.key, photos: e.value),
  ];
  final strays = [
    for (final p in photos)
      if (clusterOfPhoto[p.id] == null ||
          byCluster[clusterOfPhoto[p.id]]!.length < 2)
        p
  ];
  if (strays.isNotEmpty) rows.add(DayRow(clusterId: null, photos: strays));
  return DaySection(dayLabel: label, rows: rows, photoCount: photos.length);
}

/// 单日向量分行（option e，2026-11-15）：桶内新→旧扫，与各质心真余弦
/// 最大且 ≥ [dayClusterThreshold] 者入组（质心=成员运行均值，入组即刷新；
/// 组间平局取先建组=扫描序确定性），否则自立新组。≥2 张组成行（合成 id），
/// 单张组/无向量/维度不符并入一条散图行垫底（原序）。
DaySection _rowsOfDayVec(
    String label, List<PhotoMeta> photos, Map<String, Float32List> vecs) {
  // 众数维度守卫（R3，cloud/local 混库防垃圾 cos）：桶内以多数维度为准，
  // 平局取先遇到者（扫描序），异维视同无向量。
  final dimCount = <int, int>{};
  for (final p in photos) {
    final v = vecs[p.id];
    if (v != null) dimCount[v.length] = (dimCount[v.length] ?? 0) + 1;
  }
  var modeDim = -1;
  var modeN = 0;
  for (final e in dimCount.entries) {
    if (e.value > modeN) {
      modeN = e.value;
      modeDim = e.key;
    }
  }
  final groups = <List<PhotoMeta>>[];
  final centroids = <Float32List>[];
  for (final p in photos) {
    final v = vecs[p.id];
    if (v == null || v.length != modeDim) continue;
    var best = -1;
    var bestCos = -1.0;
    for (var g = 0; g < centroids.length; g++) {
      final c = _cosine(v, centroids[g]);
      if (c > bestCos) {
        bestCos = c;
        best = g;
      }
    }
    if (best >= 0 && bestCos >= dayClusterThreshold) {
      _absorb(centroids[best], v, groups[best].length);
      groups[best].add(p);
    } else {
      groups.add([p]);
      // 必须拷贝：vecs 值是 DB BLOB 上的视图，质心运行均值就地改写。
      centroids.add(Float32List.fromList(v));
    }
  }
  final rows = <DayRow>[];
  final inRow = <String>{};
  var seq = 0;
  for (final g in groups) {
    if (g.length >= 2) {
      // 合成 id（R5）：形如 d#<dayLabel>#<seq>，绝不写真簇 id——
      // 显示层消费面仅 album_page 行距（非 null=紧距 4），零落库。
      rows.add(DayRow(clusterId: 'd#$label#${seq++}', photos: g));
      inRow.addAll(g.map((p) => p.id));
    }
  }
  final strays = [for (final p in photos) if (!inRow.contains(p.id)) p];
  if (strays.isNotEmpty) rows.add(DayRow(clusterId: null, photos: strays));
  return DaySection(dayLabel: label, rows: rows, photoCount: photos.length);
}

/// 真余弦（visual_vec 范数 0.79-1.0 非单位，必须点积/两范数，禁裸点积）。
double _cosine(Float32List a, Float32List b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na == 0 || nb == 0) return 0.0;
  return dot / math.sqrt(na * nb);
}

/// 质心运行均值：成员 n → n+1 时 c=(c*n+v)/(n+1)。
void _absorb(Float32List c, Float32List v, int oldCount) {
  final n = oldCount + 1;
  for (var i = 0; i < c.length; i++) {
    c[i] = (c[i] * oldCount + v[i]) / n;
  }
}
