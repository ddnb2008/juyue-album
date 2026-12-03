/// S5 事件控制器：cluster + photo_meta → segmentEvents（活跃日段）→
/// travel 聚合 → 落库。
library;

import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../../core/db/event_dao.dart';
import '../../domain/photo_meta.dart' show PhotoMeta;
import '../../domain/tag_taxonomy.dart' show kMainTagNames, kScenicTagIdx;
import '../classify/cluster_arbiter.dart';
import '../scan/ingest_controller.dart';
import 'category_rules.dart';
import 'density_segments.dart';
import 'segment_profile.dart';
import 'travel_aggregate.dart';

/// 事件重建失败的用户可见固定原因：异常原文只进 debug 通道。
const String kEventRebuildFailure = '事件重建失败';

class EventState {
  const EventState({this.running = false, this.nEvents = 0, this.nTravels = 0, this.error});

  final bool running;
  final int nEvents;
  final int nTravels;
  final String? error;
}

class EventController extends Notifier<EventState> {
  @override
  EventState build() => const EventState();

  Future<void> rebuild() async {
    if (state.running) return;
    state = const EventState(running: true);
    debugPrint('[album-event] start');
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final metas = db.photoMeta.listAll();
      final metaById = {for (final m in metas) m.id: m};
      final clusterOfPid = <String, String>{};
      for (final r in db.db.select('SELECT photo_id, cluster_id FROM photo_cluster')) {
        clusterOfPid[r['photo_id'] as String] = r['cluster_id'] as String;
      }
      // 簇类目：命名簇用名称关键词，未命名用成员 modality 多数（S1 判定），
      // 其余 '其他'（文字类豁免走 modality，见 category_rules 注释）。
      final clusterNames = {
        for (final c in db.clusterDao.listAll()) c.clusterId: c.name,
      };
      // 簇链移植一期：tag 多数票兜底（事件命名联动）。
      final tagsByPhoto = {for (final t in db.photoTag.listAll()) t.photoId: t.mainTag};
      int? tagMajorityIndexOf(List<String> pids) {
        final cnt = <int, int>{};
        for (final pid in pids) {
          final t = tagsByPhoto[pid];
          if (t != null) cnt[t] = (cnt[t] ?? 0) + 1;
        }
        if (cnt.isEmpty) return null;
        return cnt.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
      }

      String? tagMajorityOf(List<String> pids) {
        final idx = tagMajorityIndexOf(pids);
        return idx == null ? null : kMainTagNames[idx];
      }

      final modByCluster = <String, Map<String, int>>{};
      clusterOfPid.forEach((pid, cid) {
        final mod = metaById[pid]?.modality.name ?? 'photo';
        modByCluster.putIfAbsent(cid, () => {})
            .update(mod, (v) => v + 1, ifAbsent: () => 1);
      });

      // 决策收敛 C：簇级 tag 计数（终审判据，与簇视图同一仲裁）。
      final tagCntByCluster = <String, Map<int, int>>{};
      clusterOfPid.forEach((pid, cid) {
        final t = tagsByPhoto[pid];
        if (t != null) {
          tagCntByCluster.putIfAbsent(cid, () => {})[t] =
              (tagCntByCluster[cid]![t] ?? 0) + 1;
        }
      });

      // 决策收敛 C（2026-09-23，双库验证后定稿）：簇名关键词命中优先，
      // 未命中走终审 tag 映射兜底。位阶反转说明（v1 tag 优先被否）：
      // 簇名是 LLM 看图后的语义浓缩，named 簇的关键词命中质量高——
      // 反例 'Cola饮料与人物合影'（锚把合影标 6 风景建筑），tag 优先
      // 会把它从语义类目倒退到锚的视觉偏差；name 未命中才轮到 tag
      // （真机库 name 命中与 tag 兜底两版"其他"同为 129/552，等效但
      // name 优先无倒退）。
      // 位阶：簇名关键词（命中时）> 终审 tag 映射 > modality 多数 > '其他'。
      String categoryOf(String cid) {
        final name = clusterNames[cid];
        final fromName =
            (name != null && name.isNotEmpty) ? categoryOfName(name) : '其他';
        if (fromName != '其他') return fromName;
        final repPid = db.clusterDao.repOf(cid);
        final repTag = repPid != null ? tagsByPhoto[repPid] : null;
        final tIdx = arbiterMainTag(
          tagCounts: tagCntByCluster[cid] ?? const {},
          repTag: repTag,
          modalityCounts: modByCluster[cid] ?? const {},
        );
        final fromTag = categoryOfMainTag(tIdx);
        if (fromTag != null) return fromTag;
        final mods = modByCluster[cid];
        if (mods == null || mods.isEmpty) return '其他';
        final top = mods.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
        return categoryOfModality(top);
      }

      // 活跃日段落模型（2026-09-24 重构）：fileName 直取 photo_meta
      //（B6 回填 AssetEntity.title 的段已删——v9 后存量 fileName 已齐，
      // 仍为 null 的行本就无侧门资格）。
      final res = segmentEvents(
        photoInputs: [
          for (final m in metas)
            (m.id, m.shootTime, m.mediaSource.name, m.fileName),
        ],
        clusterOf: (pid) => clusterOfPid[pid],
        minDayPhotos: AppConfig.eventMinDayPhotos,
        // 侧门锚：timeSource=mtime 行 exifTime 即文件 mtime；exif 行用拍摄
        // 时间近似（P0 的 md5 伪时间戳护栏语义保留——偏差 30 天内才采信）。
        mtimeOf: (pid) => metaById[pid]?.exifTime,
      );
      debugPrint('[album-event] segments=${res.segments.length} '
          'stray=${res.strayIds.length} noTime=${res.noTimeIds.length}');

      // B2 旅行判定 v2（2026-09-24 反例迭代定稿）：逐段算三判据
      // （活跃日数/最弱活跃日张数/风景占比），门槛在 aggregateTravels。
      final cands = <TravelCandidate>[];
      for (final s in res.segments.where((s) => s.members.length >= 2)) {
        final byDay = <DateTime, int>{};
        for (final m in s.members) {
          final d = DateTime(m.time.year, m.time.month, m.time.day);
          byDay[d] = (byDay[d] ?? 0) + 1;
        }
        // 活跃日 = 段内 ≥ AppConfig.eventMinDayPhotos 张的天。
        final per =
            byDay.values.where((c) => c >= AppConfig.eventMinDayPhotos).toList();
        final scenic = s.members
            .where((m) => tagsByPhoto[m.photoId] == kScenicTagIdx)
            .length;
        cands.add(TravelCandidate(
          eventKey: s.segKey,
          clusterId: s.dominantClusterId ?? 'none',
          category: s.dominantClusterId != null
              ? categoryOf(s.dominantClusterId!)
              : _categoryOfMembers(s.members, metaById),
          name: (s.dominantClusterId != null
                  ? clusterNames[s.dominantClusterId!]
                  : null) ??
              tagMajorityOf([for (final m in s.members) m.photoId]) ??
              _timeFallbackName(s.start),
          n: s.members.length,
          start: s.start,
          end: s.end,
          activeDays: per.length,
          minDayPhotos: per.isEmpty ? 0 : per.reduce(min),
          scenicPct: scenic * 100 ~/ s.members.length,
        ));
      }
      final travels = aggregateTravels(cands);
      debugPrint('[album-event] travels=${travels.length}');

      // VLM 名继承（2026-09-16 修复）：replaceAll 全删全插曾把 V7 重命名
      // 冲回三级兜底。先快照旧 VLM 事件，按成员集匹配回写（规则见
      // EventDao.inheritVlmNames）。必须在 replaceAll 删表前取。
      final inherit = EventDao.inheritVlmNames(
        oldVlm: db.eventDao.loadVlmEvents(),
        newEvents: [
          for (final s in res.segments)
            (s.segKey, s.dominantClusterId ?? 'none',
                {for (final m in s.members) m.photoId}),
        ],
      );

      // 落库。命名优先级：继承的 VLM 名 > 多主题段日期名 > 簇名 >
      // tag 多数票 > 日期名。
      // v3 段名诚实化（2026-09-25）：多主题段（杂拍日，花瓶/耳机/站牌
      // 案）fallback 名直接用日期——起名必以偏概全，不再出"其他"；
      // 单主题段维持 簇名 > tagMajorityOf > 日期链。
      // 事件行：段 = 事件，cluster_id = 段内主簇（无主簇 'none'）。
      final themesBySeg = {
        for (final s in res.segments)
          s.segKey: segmentThemes(
            memberPids: [for (final m in s.members) m.photoId],
            clusterOf: (p) => clusterOfPid[p],
            tagOf: tagsByPhoto,
            clusterNames: clusterNames,
          ),
      };
      final dateNameBySeg = {
        for (final s in res.segments)
          s.segKey: dateLabelOf(
              s.start.millisecondsSinceEpoch, s.end.millisecondsSinceEpoch),
      };
      final evRows = [
        for (final s in res.segments)
          EventRow(
            eventKey: s.segKey,
            clusterId: s.dominantClusterId ?? 'none',
            name: inherit[s.segKey] ??
                (isMultiTheme(themesBySeg[s.segKey]!)
                    ? dateNameBySeg[s.segKey]!
                    : (s.dominantClusterId != null
                            ? clusterNames[s.dominantClusterId!]
                            : null) ??
                        tagMajorityOf([for (final m in s.members) m.photoId]) ??
                        dateNameBySeg[s.segKey]!),
            nameSrc: inherit.containsKey(s.segKey) ? 'vlm' : 'fallback',
            category: s.dominantClusterId != null
                ? categoryOf(s.dominantClusterId!)
                : _categoryOfMembers(s.members, metaById),
            n: s.members.length,
            startMs: s.start.millisecondsSinceEpoch,
            endMs: s.end.millisecondsSinceEpoch,
            spanHours: s.spanHours,
          ),
      ];
      final assigns = <(String, String, String)>[
        for (final s in res.segments)
          for (final m in s.members) (m.photoId, s.segKey, m.timeSrc),
      ];
      final tRows = [
        for (var i = 0; i < travels.length; i++)
          TravelRow(
            travelId: 't$i',
            name: travels[i].name,
            n: travels[i].photos,
            startMs: travels[i].start.millisecondsSinceEpoch,
            endMs: travels[i].end.millisecondsSinceEpoch,
            memberKeys: travels[i].members.map((m) => m.eventKey).join(','),
          ),
      ];
      db.eventDao.replaceAll(evRows, assigns, tRows);
      state = EventState(
          running: false,
          nEvents: db.eventDao.countEvents(),
          nTravels: db.eventDao.countTravels());
      debugPrint('[album-event] done events=${state.nEvents} '
          'travels=${state.nTravels}');
    } catch (e) {
      state = const EventState(running: false, error: kEventRebuildFailure);
      debugPrint('[album-event] error $e');
    }
  }

  /// 时间兜底命名（簇链移植一期）：M月d日 格式。
  String _timeFallbackName(DateTime start) {
    final d = start;
    return '${d.month}月${d.day}日';
  }

  /// 无主簇段的类目兜底：成员 modality 多数 → categoryOfModality
  ///（与 categoryOf 的 modality 终审同口径）。
  String _categoryOfMembers(
      List<SegmentMember> members, Map<String, PhotoMeta> metaById) {
    final cnt = <String, int>{};
    for (final m in members) {
      final mod = metaById[m.photoId]?.modality.name ?? 'photo';
      cnt[mod] = (cnt[mod] ?? 0) + 1;
    }
    final top = cnt.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    return categoryOfModality(top);
  }
}

final eventControllerProvider =
    NotifierProvider<EventController, EventState>(EventController.new);
