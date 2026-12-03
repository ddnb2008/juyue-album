/// 回忆窗目标页：沿用按事件的「日节 + 语义簇横排」版式，但粒度=单组回忆照片。
/// 与相册按事件共用 buildDayRows（月→天→簇/散图行），不复用 PhotoGridPage 方格网。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../domain/photo_meta.dart';
import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, mergedLibraryProvider;
import '../../features/classify/day_rows.dart'
    show DaySection, buildDayRows;
import '../widgets/db_error_screen.dart';
import '../widgets/empty_state.dart';
import '../widgets/month_group.dart' show MonthSection;
import '../widgets/photo_detail_context.dart';
import '../widgets/photo_image.dart';
import '../widgets/section_header.dart' show CountPill, numeralSpans;
import '../tokens.dart' show AppType;
import 'album_page.dart' show visualVecsProvider;

/// family key：值相等（每次 build 新建 list 不会造成 provider 抖动）。
class MemoryEventsKey {
  MemoryEventsKey(List<String> photoIds)
      : photoIds = List<String>.unmodifiable(photoIds);

  /// 防御性不可变拷贝：与详情上下文共用同一副本，持有期间不会因调用方改表抖动。
  final List<String> photoIds;

  @override
  bool operator ==(Object other) => other is MemoryEventsKey && _same(other.photoIds);

  bool _same(List<String> other) {
    if (photoIds.length != other.length) return false;
    for (var i = 0; i < photoIds.length; i++) {
      if (photoIds[i] != other[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(photoIds);
}

/// 回忆组照片的事件行数据：镜像 adaptiveWeekRowsProvider 的
/// buildDayRows + clusterDao.loadMembership + visualVecsProvider 三件套，
/// 只把输入限制到本组 id。
/// ponytail: 不套 adaptiveSpanDays——回忆组只有单日或 ±3 天回退窗，
/// 逐日成节即可；若日后允许整月回忆组再引入跨日 span 拟合。
/// 可见性与按事件周视图同源（mergedLibraryProvider 按 album-merge 设置折叠 skip 成员）。
/// [visibleIds] 为过滤后的全组展示序，详情左右滑只走这批可见 id。
({List<MonthSection<DaySection>> months, List<String> visibleIds})
    buildMemoryDayRows({
  required List<PhotoMeta> library,
  required List<String> photoIds,
  required Map<String, Float32List> vecs,
  required Map<String, String> Function() loadMembership,
}) {
  final byId = <String, PhotoMeta>{for (final m in library) m.id: m};
  final visibleIds = <String>[];
  final photos = <PhotoMeta>[];
  // 组序=memoriesOf 的库序，保持稳定的详情左右滑顺序；库里已软删/已合并隐藏的行跳过。
  for (final id in photoIds) {
    final m = byId[id];
    if (m != null) {
      photos.add(m);
      visibleIds.add(id);
    }
  }
  if (photos.isEmpty) {
    return (months: const <MonthSection<DaySection>>[], visibleIds: visibleIds);
  }
  return (
    months: buildDayRows(photos, loadMembership(), vecOfPhoto: vecs),
    visibleIds: visibleIds,
  );
}

final memoryDayRowsProvider = FutureProvider.autoDispose
    .family<({List<MonthSection<DaySection>> months, List<String> visibleIds}),
        MemoryEventsKey>(
  (ref, key) async {
    final library = await ref.watch(mergedLibraryProvider.future);
    final db = await ref.watch(appDatabaseProvider.future);
    final vecs = await ref.watch(visualVecsProvider.future);
    return buildMemoryDayRows(
      library: library,
      photoIds: key.photoIds,
      vecs: vecs,
      loadMembership: () => db.clusterDao.loadMembership(),
    );
  },
);

/// 回忆窗按事件页：[title] 原样带卡片上的诚实披露句；[photoIds] 为详情左右滑全组序。
class MemoryEventsPage extends ConsumerWidget {
  const MemoryEventsPage({
    super.key,
    required this.title,
    required this.photoIds,
  });

  final String title;
  final List<String> photoIds;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = MemoryEventsKey(photoIds);
    final sections = ref.watch(memoryDayRowsProvider(key));
    final visibleIds = sections.valueOrNull?.visibleIds ?? key.photoIds;

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: sections.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => DbErrorScreen(
          onRetry: () => ref.invalidate(memoryDayRowsProvider(key)),
          detail: e.toString(),
        ),
        data: (result) => _buildBody(context, result.months, visibleIds),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    List<MonthSection<DaySection>> months,
    List<String> visibleIds,
  ) {
    final days = months.expand((m) => m.items).toList();
    if (days.isEmpty) {
      return const EmptyState(
        icon: Icons.photo_library_outlined,
        title: '库为空',
        body: '扫描后自动入库、聚类与整理',
      );
    }

    final indexOf = <String, int>{};
    for (var i = 0; i < visibleIds.length; i++) {
      indexOf.putIfAbsent(visibleIds[i], () => i);
    }
    final total = days.fold(0, (n, d) => n + d.photoCount);
    final multiDay = days.length > 1;
    final windowLabel = _windowLabel(days);

    return CustomScrollView(
      slivers: [
        // 回退组把卡片上的完整披露句带入正文头；title 换行不截断（#14）。
        if (multiDay)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 3,
                    height: 18,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 共享 SectionHeader 的标题是非 flex Text；此处整句独立排版，
                  // Expanded + 自动换行保证任何宽度下披露句逐字可读不溢出。
                  Expanded(
                    child: Text(
                      '$windowLabel · $title',
                      softWrap: true,
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(width: 8),
                  CountPill('$total 张'),
                ],
              ),
            ),
          ),
        for (final day in days)
          SliverToBoxAdapter(
            child: _MemoryDayBlock(
              section: day,
              ids: visibleIds,
              indexOf: indexOf,
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
  }

  /// 多日回退窗的区间头：天标签 'M月d日 周X' 截取日期段，新→旧故末项是起点。
  String _windowLabel(List<DaySection> days) {
    final first = days.first.dayLabel.split(' ').first;
    final last = days.last.dayLabel.split(' ').first;
    return first == last ? first : '$last-$first';
  }
}

/// 与 DayBlock 同款轻量日头 + 语义行，但点图带全组详情上下文（DayBlock 私有瓦片
/// 走 context.go 无 extra，会让左右滑脱离回忆组，故在此页按同一视觉口径重排）。
class _MemoryDayBlock extends StatelessWidget {
  const _MemoryDayBlock({
    required this.section,
    required this.ids,
    required this.indexOf,
  });

  final DaySection section;
  final List<String> ids;
  final Map<String, int> indexOf;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Text.rich(
            TextSpan(
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
              children: [
                ...numeralSpans(section.dayLabel, AppType.dateNum),
                const TextSpan(text: ' · '),
                TextSpan(text: '${section.photoCount}', style: AppType.countNum),
                const TextSpan(text: ' 张'),
              ],
            ),
            semanticsLabel: '${section.dayLabel} · ${section.photoCount} 张',
          ),
        ),
        for (final row in section.rows) ...[
          _MemoryRowStrip(
            photos: row.photos,
            gap: row.clusterId == null ? 12 : 4,
            ids: ids,
            indexOf: indexOf,
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }
}

class _MemoryRowStrip extends StatelessWidget {
  const _MemoryRowStrip({
    required this.photos,
    required this.gap,
    required this.ids,
    required this.indexOf,
  });

  final List<PhotoMeta> photos;
  final double gap;
  final List<String> ids;
  final Map<String, int> indexOf;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 120,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        itemCount: photos.length,
        separatorBuilder: (_, _) => SizedBox(width: gap),
        itemBuilder: (context, i) {
          final p = photos[i];
          final index = indexOf[p.id];
          return SizedBox(
            width: 120,
            height: 120,
            child: Semantics(
              button: true,
              label: '照片 ${p.fileName ?? p.id}',
              child: InkWell(
                key: ValueKey('memory-tile-${p.id}'),
                onTap: index == null
                    ? null
                    : () => context.pushNamed(
                          'photoDetail',
                          pathParameters: {'id': p.id},
                          extra: PhotoDetailContext(ids: ids, initialIndex: index),
                        ),
                child: PhotoImage(path: p.thumbPath, cacheWidth: 256),
              ),
            ),
          );
        },
      ),
    );
  }
}
