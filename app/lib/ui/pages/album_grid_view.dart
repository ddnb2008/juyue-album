import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:go_router/go_router.dart';

import '../../domain/photo_meta.dart';
import '../../features/album/time_granularity.dart';
import '../../features/classify/day_rows.dart' show DaySection;
import '../../features/scan/album_layout.dart'
    show AlbumLayout, albumLayoutProvider, aspectOf, waterfallColumnsProvider;
import '../widgets/albums_strip.dart';
import '../widgets/empty_state.dart';
import '../widgets/ingest_status_bar.dart';
import '../widgets/memories_strip.dart';
import '../widgets/month_group.dart';
import '../widgets/section_header.dart';
import '../widgets/photo_image.dart';
import '../widgets/text_tabs.dart';
import '../widgets/section_check_state.dart';
import 'album_page.dart'
    show
        DayBlock,
        clearAlbumSelection,
        selectionModeProvider,
        selectedIdsProvider,
        toggleIds,
        visualVecsProvider;

/// 网格视图：日/周/月粒度切换 + 等高网格↔瀑布流切换。
/// Task 4: 骨架 + 日/周/月切换。
/// Task 5: 等高网格↔瀑布流切换 + 列数自定义。
/// 版式=albumLayoutProvider（与设置页同一份偏好，U8）；列数=waterfallColumnsProvider。
class AlbumGridView extends ConsumerStatefulWidget {
  const AlbumGridView({super.key});

  @override
  ConsumerState<AlbumGridView> createState() => _AlbumGridViewState();
}

class _AlbumGridViewState extends ConsumerState<AlbumGridView> {
  @override
  Widget build(BuildContext context) {
    final granularity = ref.watch(timeGranularityProvider);
    final columnCount = ref.watch(waterfallColumnsProvider);
    final staggered = ref.watch(albumLayoutProvider) == AlbumLayout.staggered;

    return Column(
      children: [
        // 粒度切换：瀑布模式隐藏
        if (!staggered)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Row(
              children: [
                TextTabs<TimeGranularity>(
                  tabs: const [
                    (value: TimeGranularity.day, label: '日'),
                    (value: TimeGranularity.week, label: '周'),
                    (value: TimeGranularity.month, label: '月'),
                  ],
                  selected: granularity,
                  onSelected: (g) {
                    // T6：切日/周/月视图时选择锚消失，残留选择态会让点图只切勾选。
                    clearAlbumSelection(ref);
                    ref.read(timeGranularityProvider.notifier).set(g);
                  },
                ),
                const SizedBox(width: 12),
                // 版式切换按钮
                IconButton(
                  icon: const Icon(Icons.view_stream),
                  tooltip: '瀑布流',
                  onPressed: () {
                    clearAlbumSelection(ref);
                    ref.read(albumLayoutProvider.notifier).set(AlbumLayout.staggered);
                  },
                ),
              ],
            ),
          ),
        // 瀑布模式：版式切换按钮单独居右
        if (staggered)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  icon: const Icon(Icons.grid_view),
                  tooltip: '等高网格',
                  onPressed: () {
                    clearAlbumSelection(ref);
                    ref.read(albumLayoutProvider.notifier).backToLastGrid();
                  },
                ),
              ],
            ),
          ),
        // 分组内容
        Expanded(
          child: staggered
              ? _WaterfallGridView(columnCount: columnCount)
              : switch (granularity) {
                  TimeGranularity.day => const _DayGridView(),
                  TimeGranularity.week => const _WeekGridView(),
                  TimeGranularity.month => const _MonthGridView(),
                },
        ),
      ],
    );
  }
}

/// B5 U3（CRACK-b9empty）：四视图共用的加载失败空态——裸异常不上屏，
/// 异常转 debugPrint 日志通道，重试=重走该视图 provider。
EmptyState _gridLoadError(WidgetRef ref, ProviderOrFamily provider, Object e) {
  debugPrint('[album_grid] 读取失败: $e');
  return EmptyState(
    icon: Icons.error_outline,
    title: '读取失败',
    body: '数据暂时读不出来，请重试。',
    actionLabel: '重试',
    onAction: () => ref.invalidate(provider),
  );
}

/// 四视图共用的加载态：转圈旁说明在做什么（裸转圈像卡死）。
class _GridLoading extends StatelessWidget {
  const _GridLoading();

  @override
  Widget build(BuildContext context) => const Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 12),
            Text('正在整理照片…'),
          ],
        ),
      );
}

/// 瀑布流视图：月分组连续瀑布流（无视日/周/月粒度选择）。
/// 每月一条瀑布，月头 sticky。
class _WaterfallGridView extends ConsumerWidget {
  const _WaterfallGridView({required this.columnCount});

  final int columnCount;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sections = ref.watch(monthRowsProvider);

    return sections.when(
      skipLoadingOnReload: true,
      loading: () => const _GridLoading(),
      error: (e, _) => _gridLoadError(ref, monthRowsProvider, e),
      data: (years) => CustomScrollView(
        slivers: [
          // T1b：状态条钉在视口顶（11df290 热修）；回忆/相册条随内容滚走
          // （同 T1a 时间流；空库/加载态由外层 Column 兜底）。
          // 热修：扫描/管线进行中进度条必须恒在视口顶部（真机「扫描没有进度条」回归）
          const PinnedHeaderSliver(child: IngestStatusBar()),
          const SliverToBoxAdapter(child: MemoriesStrip()),
          const SliverToBoxAdapter(child: AlbumsStrip()),
          for (final year in years)
            for (final month in year.items)
              SliverMainAxisGroup(
                slivers: [
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: MonthHeaderDelegate(
                      ym: month.ym,
                      count: month.items.length,
                      selectionMode: true,
                      checkState: _monthCheckState(
                          month.items.map((p) => p.id).toList(), ref),
                      onCheckTap: () => _toggleMonthSelection(
                          month.items.map((p) => p.id).toList(), ref),
                    ),
                  ),
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    sliver: SliverMasonryGrid.count(
                      crossAxisCount: columnCount,
                      mainAxisSpacing: 4,
                      crossAxisSpacing: 4,
                      itemBuilder: (context, index) => AspectRatio(
                        aspectRatio: aspectOf(month.items[index]),
                        child: _PhotoTile(photo: month.items[index]),
                      ),
                      childCount: month.items.length,
                    ),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: 8)),
                ],
              ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }
}

/// 瀑布流/日视图共用：整月勾选状态（月 id 集合由调用方按粒度展开）。
SectionCheckState _monthCheckState(List<String> monthIds, WidgetRef ref) {
  final selectedIds = ref.watch(selectedIdsProvider);
  return sectionCheckState(monthIds, selectedIds);
}

/// 瀑布流/日视图共用：整月勾选切换——委托 album_page.toggleIds 三站共享实现。
void _toggleMonthSelection(List<String> monthIds, WidgetRef ref) {
  toggleIds(ref, monthIds,
      allSelected:
          sectionCheckState(monthIds, ref.read(selectedIdsProvider)) ==
              SectionCheckState.all);
}

/// 日视图整月 id 集：月 → 天 → 行 → 照片。
List<String> _dayMonthIds(MonthSection<DaySection> m) =>
    m.items.expand((d) => d.rows).expand((r) => r.photos).map((p) => p.id).toList();

/// 日视图：月标题 + 天标题 + 照片网格。
class _DayGridView extends ConsumerWidget {
  const _DayGridView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sections = ref.watch(dayRowsProvider);
    // R1-2/R1b-0：网格列数跟随相册版式；瀑布态/缺省回落同一默认源。
    final gridColumns = ref.watch(albumLayoutProvider).gridColumns ??
        AlbumLayout.defaultLayout.gridColumns!;

    return sections.when(
      skipLoadingOnReload: true,
      loading: () => const _GridLoading(),
      error: (e, _) => _gridLoadError(ref, dayRowsProvider, e),
      data: (months) => CustomScrollView(
        slivers: [
          // T1b：状态条钉在视口顶（11df290 热修）；回忆/相册条随内容滚走
          // （同 T1a 时间流；空库/加载态由外层 Column 兜底）。
          const PinnedHeaderSliver(child: IngestStatusBar()),
          const SliverToBoxAdapter(child: MemoriesStrip()),
          const SliverToBoxAdapter(child: AlbumsStrip()),
          for (final m in months)
            SliverMainAxisGroup(
              slivers: [
                SliverPersistentHeader(
                  pinned: true,
                  delegate: MonthHeaderDelegate(
                    ym: m.ym,
                    count: _photoCount(m),
                    selectionMode: true,
                    checkState: _monthCheckState(_dayMonthIds(m), ref),
                    onCheckTap: () => _toggleMonthSelection(_dayMonthIds(m), ref),
                  ),
                ),
                for (final d in m.items)
                  ..._buildGridSlivers(
                    SectionHeader(d.dayLabel,
                        count: d.photoCount, serifDate: true),
                    d.rows.expand((r) => r.photos).toList(),
                    columns: gridColumns,
                  ),
              ],
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }

  static int _photoCount(MonthSection<DaySection> m) =>
      m.items.fold(0, (n, d) => n + d.rows.fold(0, (k, r) => k + r.photos.length));
}

/// 分节网格 sliver 三件套：节头 + 等高网格 + 底部间距（日/周/月视图共用）。
/// 列数跟随相册版式（R1-2）；返回 sliver 列表以支持虚拟化（避免 shrinkWrap: true）。
List<Widget> _buildGridSlivers(
    Widget header, List<PhotoMeta> photos, {required int columns}) {
  return [
    // 标题
    SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
        child: header,
      ),
    ),
    // 网格
    SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      sliver: SliverGrid(
        delegate: SliverChildBuilderDelegate(
          (context, index) => _PhotoTile(photo: photos[index]),
          childCount: photos.length,
        ),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisSpacing: 4,
          crossAxisSpacing: 4,
        ),
      ),
    ),
    // 底部间距
    const SliverToBoxAdapter(child: SizedBox(height: 8)),
  ];
}

/// 周视图（设计 #15）：自适应粒度——单日成节走 DayBlock 自带日头，
/// 多日节外层头=勾选 + 区间标题，内部仍逐天复用事件视图的语义行（isGridLayout 写死 false）。
/// ponytail: 单日爆发（数百张/日）靠簇行横滑承载；若仍卡才按行分批，当前无需求。
class _WeekGridView extends ConsumerWidget {
  const _WeekGridView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 与事件视图共享同一次向量解码；周 tab 不再 watch weekRowsProvider。
    ref.watch(visualVecsProvider);
    final sections = ref.watch(adaptiveWeekRowsProvider);

    return sections.when(
      skipLoadingOnReload: true,
      loading: () => const _GridLoading(),
      error: (e, _) => _gridLoadError(ref, adaptiveWeekRowsProvider, e),
      data: (years) => CustomScrollView(
        slivers: [
          const PinnedHeaderSliver(child: IngestStatusBar()),
          const SliverToBoxAdapter(child: MemoriesStrip()),
          const SliverToBoxAdapter(child: AlbumsStrip()),
          for (final year in years) ...[
            SliverPersistentHeader(
              pinned: true,
              delegate: _YearHeaderDelegate(year: year.year),
            ),
            for (final section in year.items)
              SliverMainAxisGroup(
                slivers: [
                  if (section.days.length > 1)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                        child: Row(
                          children: [
                            _buildCheckIcon(
                              sectionCheckState(_sectionIds(section),
                                  ref.watch(selectedIdsProvider)),
                              _sectionIds(section),
                              ref,
                            ),
                            Expanded(
                              child: SectionHeader(section.label,
                                  count: section.photoCount),
                            ),
                          ],
                        ),
                      ),
                    ),
                  for (final day in section.days)
                    SliverToBoxAdapter(
                      child: DayBlock(
                        section: day,
                        isGridLayout: false,
                        showHeader: section.days.length == 1,
                      ),
                    ),
                ],
              ),
          ],
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }

  /// 粗节勾选：整节所有天的照片 id（跨天时间窗）。
  List<String> _sectionIds(AdaptiveWeekSection section) => section.days
      .expand((d) => d.rows)
      .expand((r) => r.photos)
      .map((p) => p.id)
      .toList();
}

/// 月视图：年份分组 + 月标题 + 照片网格。
class _MonthGridView extends ConsumerWidget {
  const _MonthGridView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sections = ref.watch(monthRowsProvider);
    // R1b-0：月视图网格列数跟随相册版式（与日视图同款默认源）。
    final gridColumns = ref.watch(albumLayoutProvider).gridColumns ??
        AlbumLayout.defaultLayout.gridColumns!;

    return sections.when(
      skipLoadingOnReload: true,
      loading: () => const _GridLoading(),
      error: (e, _) => _gridLoadError(ref, monthRowsProvider, e),
      data: (years) => CustomScrollView(
        slivers: [
          // T1b：状态条钉在视口顶（11df290 热修）；回忆/相册条随内容滚走
          // （同 T1a 时间流；空库/加载态由外层 Column 兜底）。
          const PinnedHeaderSliver(child: IngestStatusBar()),
          const SliverToBoxAdapter(child: MemoriesStrip()),
          const SliverToBoxAdapter(child: AlbumsStrip()),
          for (final year in years)
            SliverMainAxisGroup(
              slivers: [
                // 年份标题
                SliverPersistentHeader(
                  pinned: true,
                  delegate: _YearHeaderDelegate(year: year.year),
                ),
                for (final month in year.items)
                  ..._buildMonthGridSlivers(month, ref, columns: gridColumns),
              ],
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }
}

/// 月分组：选择态勾选钮 + 标题 + 照片网格（等高）——结构走共享 [_buildGridSlivers]。
List<Widget> _buildMonthGridSlivers(
    MonthSection<PhotoMeta> section, WidgetRef ref, {required int columns}) {
  final selectionMode = ref.watch(selectionModeProvider);
  final selectedIds = ref.watch(selectedIdsProvider);
  final allPhotoIds = section.items.map((p) => p.id).toList();
  final checkState = sectionCheckState(allPhotoIds, selectedIds);

  return _buildGridSlivers(
    Row(
      children: [
        if (selectionMode) _buildCheckIcon(checkState, allPhotoIds, ref),
        SectionHeader(section.ym, count: section.items.length),
      ],
    ),
    section.items,
    columns: columns,
  );
}

Widget _buildCheckIcon(SectionCheckState state, List<String> photoIds, WidgetRef ref) {
  final scheme = Theme.of(ref.context).colorScheme;
  final (:icon, :color) = sectionCheckIconColor(state, scheme);

  return IconButton(
    icon: Icon(icon, color: color, size: 20),
    onPressed: () =>
        toggleIds(ref, photoIds, allSelected: state == SectionCheckState.all),
  );
}

/// 年份标题委托（轻量化）。
/// year = -1 是未知时间哨兵，显示「未知时间」而非「-1年」。
class _YearHeaderDelegate extends SliverPersistentHeaderDelegate {
  _YearHeaderDelegate({required this.year});

  final int year;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    final label = year == -1 ? '未知时间' : '$year年';
    return SizedBox(
      height: maxExtent,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Text(
          label,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ),
    );
  }

  @override
  double get maxExtent => 48;

  @override
  double get minExtent => 48;

  @override
  bool shouldRebuild(covariant _YearHeaderDelegate oldDelegate) => year != oldDelegate.year;
}

/// 照片瓦片（简化版，无 group 信息）。B1 批：补点按链路——此前整 tab
/// 照片点击零响应，现与 album_page._PhotoTile 同 idiom（Semantics+Hero+
/// InkWell；tap=选择模式切选择/非选择进详情，长按进选择模式）。
class _PhotoTile extends ConsumerWidget {
  const _PhotoTile({required this.photo});

  final PhotoMeta photo;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selectionMode = ref.watch(selectionModeProvider);
    final isSelected = ref.watch(selectedIdsProvider).contains(photo.id);
    return Semantics(
      label:
          photo.fileName != null ? '照片 ${photo.fileName}' : '照片',
      button: true,
      child: Hero(
        tag: 'photo-${photo.id}',
        child: InkWell(
          onTap: () {
            if (selectionMode) {
              toggleIds(ref, [photo.id], allSelected: isSelected);
            } else {
              context.go('/photo/${Uri.encodeComponent(photo.id)}');
            }
          },
          onLongPress: () =>
              toggleIds(ref, [photo.id], allSelected: isSelected),
          child: Stack(
            fit: StackFit.expand,
            children: [
              PhotoImage(path: photo.thumbPath, cacheWidth: 256),
              if (selectionMode)
                Positioned(
                  top: 4,
                  right: 4,
                  child: Icon(
                    isSelected
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: isSelected ? Colors.blue : Colors.white70,
                    size: 24,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}