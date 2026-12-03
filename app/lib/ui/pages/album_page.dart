import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:go_router/go_router.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../domain/photo_meta.dart';
import '../../features/classify/day_rows.dart';
import '../../features/pipeline/pipeline_controller.dart';
import '../../features/scan/album_layout.dart';
import '../../features/scan/ingest_controller.dart';
import '../../features/scan/permission_controller.dart';
import '../motion.dart';
import '../tokens.dart';
import '../widgets/dedup_badge.dart';
import '../widgets/db_error_screen.dart';
import '../widgets/empty_state.dart';
import '../widgets/ingest_status_bar.dart';
import '../widgets/albums_strip.dart';
import '../widgets/memories_strip.dart';
import '../widgets/month_group.dart';
import '../widgets/photo_image.dart';
import '../widgets/pipeline_banner.dart';
import '../widgets/section_header.dart';
import '../widgets/section_check_state.dart';
import '../widgets/skeletons.dart';
import '../widgets/text_tabs.dart';
import '../widgets/video_badge.dart';
import 'album_grid_view.dart';
import 'search_sheet.dart' show showSearchSheet;
import 'settings_page.dart' show advancedGroupingProvider;

/// 事件视图布局模式（胶片↔网格）
final eventsGridLayoutProvider = StateProvider((_) => false);

/// AppBar.bottom 分组标签行高度：TextTabs 实际内容 ≈43（14px 中文文本+指示器+内边距），
/// 留少量缓冲吸收字体度量差；AppBar 内空隙由工具栏与标签行之间吸收，视觉无感。
const double _kGroupTabsBarHeight = 48;

/// 多选模式状态
final selectionModeProvider = StateProvider<bool>((_) => false);

/// 选中的照片ID集合
final selectedIdsProvider = StateProvider<Set<String>>((_) => {});

/// 离开相册页或切换相册视图时清空多选态（T6：选择态残留会让点图只切勾选、
/// 看起来像「点图点不开」）。仅本地入口/返回键调用；相册内部导航与旋转不在此清。
/// 助手页的待确认卡由独立会话状态承载，不受本函数影响。
void clearAlbumSelection(WidgetRef ref) {
  ref.read(selectionModeProvider.notifier).state = false;
  ref.read(selectedIdsProvider.notifier).state = {};
}

/// 选择切换三站共享（月头/节头勾选/单图 tap+长按）：
/// 集合复制 → removeAll/addAll → selectionMode 收敛写 → selectedIds 落回。
/// [allSelected]=真 → 移出（整节可清空选择态）；否则加入。
void toggleIds(WidgetRef ref, List<String> ids, {required bool allSelected}) {
  final newSet = Set<String>.from(ref.read(selectedIdsProvider));

  if (allSelected) {
    newSet.removeAll(ids);
    ref.read(selectionModeProvider.notifier).state = newSet.isNotEmpty;
  } else {
    newSet.addAll(ids);
    ref.read(selectionModeProvider.notifier).state = true;
  }

  ref.read(selectedIdsProvider.notifier).state = newSet;
}

/// 日期标签格式化辅助函数。
String _formatDateLabel(DateTime? exifTime) => exifTime != null
    ? '${exifTime.year}-${exifTime.month.toString().padLeft(2, '0')}-${exifTime.day.toString().padLeft(2, '0')}'
    : '未知时间';

/// 分组维度：按目录（P0 dir_name）/ 按类型（modality）/ 按事件 / 网格
///（2026-10-01 改版：月→天→行，行=同簇当天切片，散图行小图垫底）。
enum GroupBy { dir, modality, events, grid }

/// 相册页（S1 → UI 改版 2026-09-02）：
///
/// - 分组 tab（事件/网格 + 高级组目录/类型）：普通 AppBar + TextTabs + 分组视图
/// - 扫描状态折叠为顶部一行小状态条，不再挤压网格
class AlbumPage extends ConsumerStatefulWidget {
  const AlbumPage({super.key});

  @override
  ConsumerState<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends ConsumerState<AlbumPage> with WidgetsBindingObserver {
  GroupBy _groupBy = GroupBy.events;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    debugPrint('[lifecycle] observe added mounted=$mounted');
    // 首帧后触发自动增量（已授权且库非空时；否则等首扫 CTA）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // #253：post-frame 回调校验 mounted，防止 widget 已卸载仍触发。
      if (!mounted) return;
      ref.read(ingestControllerProvider.notifier).ensureAutoSync();
      // B7 增量管线：入口自动跑（幂等，无新增时 noop）。
      unawaited(
          ref.read(pipelineControllerProvider.notifier).runIfNeeded());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    debugPrint('[lifecycle] observer removed');
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    debugPrint('[lifecycle] memoryPressure');
    super.didHaveMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      final st = ref.read(ingestControllerProvider);
      debugPrint('[lifecycle] resumed phase=${st.phase} syncing=${st.syncing} '
          'interrupted=${st.interrupted} hasLibrary=${st.hasLibrary}');
      // 回前台先重查权限：用户可能在系统设置收回/首次授权，provider 里
      // 还是陈旧值。unawaited 不阻塞 UI；onAppResumed 内部另有实时校验兜底。
      unawaited(ref.read(permissionControllerProvider.notifier).refresh());
      // D-1：onAppResumed 内部先回落 reconciled 再重查 DB/SP，首帧中性。
      ref.read(ingestControllerProvider.notifier).onAppResumed();
      // A6：后台期间管线可能被冻结/中断，回前台必须重算 todo 续跑。
      // 残态由 runIfNeeded 内部的 _inFlight 判据清扫，不会被 running 永久挡住。
      unawaited(ref.read(pipelineControllerProvider.notifier).runIfNeeded());
    } else if (s == AppLifecycleState.paused) {
      debugPrint('[lifecycle] paused');
      ref.read(pipelineControllerProvider.notifier).notePaused();
    } else if (s == AppLifecycleState.detached) {
      // A7：引擎被 OS 收尾只落一行日志（与崩溃区分）；不主动关库——
      // 主动 close 与在飞 future 竞态（审计否决），WAL 自恢复。
      debugPrint('[lifecycle] detached：引擎收尾（不主动关库，WAL 自恢复）');
    }
  }

  void _clearSelection() => clearAlbumSelection(ref);

  /// 全选/取消全选切换：当前库全部存活照片入选择；再点清空回选择空态（不退出选择模式）。
  Future<void> _toggleSelectAll() async {
    final db = await ref.read(appDatabaseProvider.future);
    final allIds = db.photoMeta.aliveIds().toSet();
    final currentSelected = ref.read(selectedIdsProvider);

    // 空库禁用（但按钮仍存在，onPressed=null 处理）
    if (allIds.isEmpty) return;

    // 检查是否已全选：currentSelected 包含 allIds 的所有元素
    final isAllSelected = allIds.every(currentSelected.contains);

    if (isAllSelected) {
      // 已全选 → 清空选择但保持选择模式
      ref.read(selectedIdsProvider.notifier).state = {};
    } else {
      // 未全选 → 全选
      ref.read(selectedIdsProvider.notifier).state = allIds;
    }
    // 保持选择模式开启
    ref.read(selectionModeProvider.notifier).state = true;
  }

  /// 批量标收藏：单条 SQL IN 批量更新（T8 N+1 修复）
  Future<void> _batchFavorite() async {
    final selectedIds = ref.read(selectedIdsProvider);
    if (selectedIds.isEmpty) return;

    final db = await ref.read(appDatabaseProvider.future);
    // #255：await 后校验 mounted，防止 widget 已卸载仍操作。
    if (!mounted) return;
    db.photoMeta.setFavoriteBatch(selectedIds, true);
    // Bump library version to invalidate favorites count
    ref.read(libraryVersionProvider.notifier).bump();
    _clearSelection();
  }

  /// 批量删除：确认后调 markDeleted 进回收站
  Future<void> _batchDelete() async {
    final selectedIds = ref.read(selectedIdsProvider);
    if (selectedIds.isEmpty) return;

    final count = selectedIds.length;
    final ok = await showDialog<bool>(
      context: context,
      // H1：builder 用弹层自身的 ctx——对话框挂根 Navigator，页面 context
      // 会解析到分支 Navigator，pop 弹掉相册页本体（release 空分支黑屏）
      // 且 markDeleted 从未执行。
      builder: (ctx) => AlertDialog(
        title: const Text('删除照片？'),
        content: Text('将删除 $count 张照片（进回收站可恢复）'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    // #255：await 后校验 mounted。
    if (!mounted) return;

    final db = await ref.read(appDatabaseProvider.future);
    db.photoMeta.markDeleted(selectedIds.toList());
    // R2-5：删除落库后 bump 库版本，网格即时刷新（镜像 _batchFavorite）。
    ref.read(libraryVersionProvider.notifier).bump();
    _clearSelection();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('照片已移入回收站，可恢复'),
        action: SnackBarAction(
          label: '查看回收站',
          onPressed: () => context.pushNamed('trash'),
        ),
      ));
    }
  }

  /// 移动分组：弹 bottom sheet 列簇，用户选后批量调 reassignPhoto
  Future<void> _showMoveSheet() async {
    final selectedIds = ref.read(selectedIdsProvider);
    if (selectedIds.isEmpty) return;

    final db = await ref.read(appDatabaseProvider.future);
    final clusters = db.clusterDao.listAll();

    if (!mounted) return;
    if (clusters.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂无分组')),
      );
      return;
    }

    final selected = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('移动到分组', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          ),
          for (final c in clusters)
            ListTile(
              title: Text(c.name ?? '未命名分组'),
              subtitle: Text('${c.size} 张'),
              onTap: () => Navigator.pop(ctx, c.clusterId),
            ),
        ],
      ),
    );

    if (selected != null) {
      db.clusterDao.reassignPhotoBatch(selectedIds, selected);
      _clearSelection();
    }
  }

  @override
  Widget build(BuildContext context) {
    final permission = ref.watch(permissionControllerProvider);
    // 扫描完成（全量/增量）后自动接 B7 管线。
    ref.listen<IngestState>(ingestControllerProvider, (prev, next) {
      if (prev?.phase != IngestPhase.done &&
          next.phase == IngestPhase.done) {
        // T5：扫完先消费排队的手动重试（恰好一次），无排队则走原自动触发。
        unawaited(
            ref.read(pipelineControllerProvider.notifier).runAfterIngest());
      }
    });
    // 管线整轮完成：一次性提示（此前横幅静默消失，用户不知道整理好了）。
    ref.listen<PipelineState>(pipelineControllerProvider, (prev, next) {
      if (prev?.phase == PipelinePhase.running &&
          next.phase == PipelinePhase.done &&
          context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('照片整理完成')));
      }
    });

    // 管线进度条（2026-09-13）：前台可视化 stage + pending——OCR/打标
    // 等长 stage 无反馈会让用户以为卡死（真机实测反馈）。
    final pipeline = ref.watch(pipelineControllerProvider);
    final running = pipeline.phase == PipelinePhase.running;
    final selectionMode = ref.watch(selectionModeProvider);
    final selectedIds = ref.watch(selectedIdsProvider);
    // T1a：分组标签行上移 AppBar.bottom（原钉在 body Column 顶部）。
    // 构建分组选项：基础组始终存在，高级组根据设置动态显示
    final advancedGrouping = ref.watch(advancedGroupingProvider);
    final tabs = <({GroupBy value, String label})>[
      (value: GroupBy.events, label: '按事件'),
      (value: GroupBy.grid, label: '网格'),
    ];
    if (advancedGrouping) {
      tabs.addAll(const [
        (value: GroupBy.dir, label: '按目录'),
        (value: GroupBy.modality, label: '按类型'),
      ]);
    }
    return PopScope(
      canPop: !selectionMode,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (selectionMode) {
          _clearSelection();
        }
      },
      child: Scaffold(
      appBar: AppBar(
        title: selectionMode
            ? Text(
                '已选 ${selectedIds.length} 张',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              )
            : const Text('相册'),
        leading: selectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: _clearSelection,
              )
            : null,
        actions: [
          if (selectionMode) ...[
            IconButton(
              icon: const Icon(Icons.select_all),
              tooltip: '全选',
              onPressed: _toggleSelectAll,
            ),
            IconButton(
              icon: const Icon(Icons.favorite_border),
              tooltip: '标收藏',
              onPressed: selectedIds.isEmpty ? null : _batchFavorite,
            ),
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined),
              tooltip: '移动到分组',
              onPressed: selectedIds.isEmpty ? null : _showMoveSheet,
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: '删除',
              onPressed: selectedIds.isEmpty ? null : _batchDelete,
            ),
          ] else ...[
            IconButton(
              icon: const Icon(Icons.search),
              tooltip: '搜索',
              onPressed: () => showSearchSheet(context),
            ),
            IconButton(
              icon: const Icon(Icons.map_outlined),
              tooltip: '地图',
              onPressed: () => context.push('/map'),
            ),
            if (_groupBy == GroupBy.events) const _LayoutToggleAction(),
            const _RescanAction(),
            IconButton(
              icon: const Icon(Icons.settings_outlined),
              tooltip: '设置',
              onPressed: () => context.push('/settings'),
            ),
          ],
        ],
        bottom: permission == PermissionState.granted
            ? PreferredSize(
                preferredSize: const Size.fromHeight(_kGroupTabsBarHeight),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: TextTabs<GroupBy>(
                    tabs: tabs,
                    selected: _groupBy,
                    onSelected: (g) {
                      // T6：切视图时选择锚消失，残留选择态会让点图只切勾选。
                      clearAlbumSelection(ref);
                      setState(() => _groupBy = g);
                    },
                  ),
                ),
              )
            : null,
      ),
      bottomNavigationBar: AnimatedSize(
        duration: kMotionStandard,
        curve: Curves.easeOutCubic,
        alignment: Alignment.bottomCenter,
        child: running
            ? PipelineBanner(stage: pipeline.stage, pending: pipeline.pending)
            : pipeline.phase == PipelinePhase.error
                ? PipelineErrorBanner(
                    stage: pipeline.stage,
                    error: pipeline.error,
                    retryQueued: pipeline.retryQueued,
                    onRetry: () => ref
                        .read(pipelineControllerProvider.notifier)
                        .requestManualRetry(),
                  )
                : const SizedBox(width: double.infinity),
      ),
      body: switch (permission) {
        PermissionState.granted => _LibraryBody(groupBy: _groupBy),
        PermissionState.denied => EmptyState(
            icon: Icons.lock_outline,
            title: '需要相册权限以扫描照片',
            actionLabel: '申请相册权限',
            onAction: () =>
                ref.read(permissionControllerProvider.notifier).request(),
          ),
        PermissionState.permanentlyDenied => EmptyState(
            icon: Icons.no_photography_outlined,
            title: '相册权限已被拒绝，请在系统设置中开启',
            actionLabel: '去系统设置',
            onAction: openAppSettings,
          ),
      },
    ),
    );
  }
}

/// 顶栏扫描入口（2026-11-21 用户定稿）：增量收录专用，startFullScan 仅内部/首扫/调试路径。
/// 活动点=「MediaStore 有新照片可收」，不是忙碌指示；后台忙时反而隐藏。
class _RescanAction extends ConsumerWidget {
  const _RescanAction();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ingest = ref.watch(ingestControllerProvider);
    final pipeline = ref.watch(pipelineControllerProvider);
    final busy = ingest.phase == IngestPhase.scanning ||
        ingest.syncing ||
        pipeline.phase == PipelinePhase.running ||
        !ingest.reconciled;
    return IconButton(
      icon: !busy && ingest.incrementHint
          ? Badge(
              backgroundColor: Theme.of(context).colorScheme.primary,
              child: const Icon(Icons.refresh),
            )
          : const Icon(Icons.refresh),
      tooltip: busy ? '正在处理…' : '扫描新照片',
      onPressed: busy
          ? null
          : () {
              HapticFeedback.selectionClick();
              ref.read(ingestControllerProvider.notifier).runIncrementalNow();
            },
    );
  }
}

/// 事件视图布局切换（胶片↔网格）。
class _LayoutToggleAction extends ConsumerWidget {
  const _LayoutToggleAction();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isGrid = ref.watch(eventsGridLayoutProvider);
    return IconButton(
      icon: Icon(isGrid ? Icons.view_carousel_outlined : Icons.grid_view_outlined),
      tooltip: isGrid ? '切换到胶片' : '切换到网格',
      onPressed: () {
        HapticFeedback.selectionClick();
        // T6 修环：胶片↔网格是事件视图内的另一处布局切换，也必须清选择态，
        // 否则切回后点图仍只切勾选（与分组/粒度/版式切换同因）。
        clearAlbumSelection(ref);
        ref.read(eventsGridLayoutProvider.notifier).state = !isGrid;
      },
    );
  }
}

/// 已授权主体：分组视图主体（状态条/回忆条/相册条见下方条件——
/// T1a+T1b：任一视图有数据时移入对应滚动视图 sliver 随内容滚走）。
class _LibraryBody extends ConsumerWidget {
  const _LibraryBody({required this.groupBy});

  final GroupBy groupBy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // E25：库打开失败（损坏/迁移失败）时全库 provider 卡 AsyncError，
    // 必须在任何 DB 消费者之前拦截出兜底屏，否则用户只见永转圈。
    final dbAsync = ref.watch(appDatabaseProvider);
    if (dbAsync.hasError) {
      return DbErrorScreen(
        detail: dbAsync.error?.toString(),
        onRetry: () => ref.invalidate(appDatabaseProvider),
      );
    }
    final photos = ref.watch(mergedLibraryProvider);
    final ingest = ref.watch(ingestControllerProvider);
    // R1b-1：骨架列数跟随相册版式；瀑布态无网格列数，回落默认档。
    final skeletonColumns = ref.watch(albumLayoutProvider).gridColumns ??
        AlbumLayout.defaultLayout.gridColumns!;

    // T1a+T1b：三根条去钉死。任一视图（事件/网格/目录/类型）有数据 →
    // 移入对应滚动视图的 sliver（_DayRowsView / 网格四个子视图 / _GroupList）；
    // 空库/加载/出错态（滚动视图未渲染）仍钉在 Column 顶部，行为不变。
    final stripsInBody = photos.maybeWhen(
      skipLoadingOnReload: true,
      data: (list) => list.isEmpty,
      orElse: () => true,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (stripsInBody) ...[
          const IngestStatusBar(),
          const MemoriesStrip(),
          const AlbumsStrip(),
        ],
        Expanded(
          // 全部↔分组切换 fade-through（此前硬切）。
          child: FadeThroughSwitcher(
            child: KeyedSubtree(
              key: ValueKey(groupBy),
              child: photos.when(
                skipLoadingOnReload: true,
                loading: () => SkeletonGrid(crossAxisCount: skeletonColumns),
                error: (e, _) => DbErrorScreen(
                  onRetry: () => ref.invalidate(mergedLibraryProvider),
                  detail: e.toString(),
                ),
                data: (list) => list.isEmpty
                    // D-1：对账未落位=中性占位；扫描/增量进行中=骨架；
                    // 只有落位后确实空库才给首扫引导。
                    ? (!ingest.reconciled
                        ? const _ReconcilingPlaceholder()
                        : (ingest.phase == IngestPhase.scanning ||
                                ingest.syncing
                            ? SkeletonGrid(crossAxisCount: skeletonColumns)
                            : EmptyState(
                                icon: Icons.photo_library_outlined,
                                title: '库为空',
                                body: '扫描后自动入库、聚类与整理',
                                actionLabel: '扫描照片',
                                onAction: () => ref
                                    .read(ingestControllerProvider.notifier)
                                    .startFullScan(),
                              )))
                    : _GroupedBody(photos: list, groupBy: groupBy),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// D-1：库状态未对账完成时的中性空态——不说「库为空」、不诱导首扫。
class _ReconcilingPlaceholder extends StatelessWidget {
  const _ReconcilingPlaceholder();

  @override
  Widget build(BuildContext context) => const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Text('正在确认相册状态…'),
        ),
      );
}

/// 分组模式主体（原 _PhotoGroups + _GridChunk）。
class _GroupedBody extends ConsumerWidget {
  const _GroupedBody({required this.photos, required this.groupBy});

  final List<PhotoMeta> photos;
  final GroupBy groupBy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 分类（簇）视图 2026-09-29 迁至分类页第三版：三域簇列表——
    // 相册页保留 全部/按目录/按类型/按事件 四段。
    if (groupBy == GroupBy.events) return const _DayRowsView();
    if (groupBy == GroupBy.grid) return const AlbumGridView();
    return _GroupList(photos: photos, groups: _group(photos, groupBy));
  }

  static Map<String, List<PhotoMeta>> _group(
      List<PhotoMeta> photos, GroupBy groupBy) {
    final groups = <String, List<PhotoMeta>>{};
    if (groupBy == GroupBy.dir) {
      for (final p in photos) {
        final key = p.dirName == null || p.dirName!.isEmpty ? '（散图）' : p.dirName!;
        groups.putIfAbsent(key, () => []).add(p);
      }
    } else if (groupBy == GroupBy.modality) {
      for (final p in photos) {
        groups.putIfAbsent(p.modality.label, () => []).add(p);
      }
    }
    return groups;
  }
}

/// 事件视图数据（2026-10-01 真机验收改版：行 = 簇当天切片）：
/// mergedLibrary（内部 watch libraryVersion，聚类重建 bump 后自动刷新）
/// × photo_cluster 映射 → 月/天/行分组。
/// 注意：增量新照片在下次聚类重建前落散图行（既定行为，见纯函数注释）。
/// 2026-11-15 option e：传 visual_vec 全量向量，行改按天低阈聚类。

/// visual_vec 全量向量（按天行聚类供料）：按 libraryVersion 记忆化——
/// 版本不变不重解码（event-row-spec-F2 修正6：全量解码 8-20MB，禁每
/// rebuild 重跑；非 autoDispose 常驻，多视图共享同一次解码）。空表
/// （未 enrich/本地无模型）→ buildDayRows 自动退回旧簇切片路径。
final visualVecsProvider =
    FutureProvider<Map<String, Float32List>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.visualVec.loadAll();
});

final dayRowsProvider =
    FutureProvider<List<MonthSection<DaySection>>>((ref) async {
  final photos = await ref.watch(mergedLibraryProvider.future);
  final db = await ref.read(appDatabaseProvider.future);
  final vecs = await ref.watch(visualVecsProvider.future);
  return buildDayRows(photos, db.clusterDao.loadMembership(),
      vecOfPhoto: vecs);
});

/// 事件视图：月（粘性头）→ 天（节头+张数）→ 横向胶片行或换行网格。
/// 行 = 同簇当天切片或散图行；图统一 104 不分大小，区分信号两个：
/// 行与行隔 8（行边界=组边界），散图行图间距 12 比簇行 3 宽（松散感）。
/// 行本身无点按（点单图进详情，复用现有）。
/// Task 3：新增胶片↔换行网格切换。
class _DayRowsView extends ConsumerWidget {
  const _DayRowsView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sections = ref.watch(dayRowsProvider);
    final isGridLayout = ref.watch(eventsGridLayoutProvider);
    final selectionMode = ref.watch(selectionModeProvider);
    final selectedIds = ref.watch(selectedIdsProvider);
    // R1b-1：骨架列数跟随相册版式（与网格内容同款默认源）。
    final skeletonColumns = ref.watch(albumLayoutProvider).gridColumns ??
        AlbumLayout.defaultLayout.gridColumns!;

    return sections.when(
      skipLoadingOnReload: true,
      loading: () => SkeletonGrid(crossAxisCount: skeletonColumns),
      error: (e, _) => Center(child: Text('读取事件失败：$e')),
      data: (months) => CustomScrollView(
        slivers: [
          // T1a：状态条钉在视口顶（2026-11-14 热修 11df290）；回忆/相册条
          // 随内容滚走。空库/加载态仍由
          // _LibraryBody 的 Column 兜底保持原样；IngestStatusBar 空闲
          // AnimatedSize 收起在 sliver 内照常生效；月粘性头不受影响。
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
                    selectionMode: selectionMode,
                    checkState: _getMonthCheckState(m, selectedIds),
                    onCheckTap: selectionMode
                        ? () => _toggleMonthSelection(m, ref)
                        : null,
                  ),
                ),
                for (final d in m.items)
                  SliverToBoxAdapter(
                      child: DayBlock(section: d, isGridLayout: isGridLayout)),
              ],
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }

  SectionCheckState _getMonthCheckState(
      MonthSection<DaySection> m, Set<String> selectedIds) {
    final monthIds =
        m.items.expand((d) => d.rows).expand((r) => r.photos).map((p) => p.id);
    return sectionCheckState(monthIds, selectedIds);
  }

  void _toggleMonthSelection(
      MonthSection<DaySection> m, WidgetRef ref) {
    final selectedIds = ref.read(selectedIdsProvider);
    final monthIds = m.items
        .expand((d) => d.rows)
        .expand((r) => r.photos)
        .map((p) => p.id)
        .toList();
    final checkState = sectionCheckState(monthIds, selectedIds);
    toggleIds(ref, monthIds, allSelected: checkState == SectionCheckState.all);
  }
}

int _photoCount(MonthSection<DaySection> m) =>
    m.items.fold(0, (n, d) => n + d.rows.fold(0, (k, r) => k + r.photos.length));

/// 天块：轻量日节头（Google Photos 式：淡色小字，张数不换行）+ 行列表或网格。
/// [showHeader]=false 供周 tab 多天节复用：外层节头代替日头，避免双标题。
class DayBlock extends ConsumerWidget {
  const DayBlock({
    super.key,
    required this.section,
    this.isGridLayout = false,
    this.showHeader = true,
  });

  final DaySection section;
  final bool isGridLayout;
  final bool showHeader;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = section.photoCount; // 直接使用缓存
    final scheme = Theme.of(context).colorScheme;
    final selectionMode = ref.watch(selectionModeProvider);
    final selectedIds = ref.watch(selectedIdsProvider);
    final allPhotoIds = section.rows.expand((r) => r.photos).map((p) => p.id).toList();
    final checkState = sectionCheckState(allPhotoIds, selectedIds);

    // 网格/胶片两分支共用的日节头（勾选框 + 「日期 · N 张」）
    // 周 tab 多天节由外层节头代替日头（showHeader:false）。
    final header = showHeader
        ? Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(
              children: [
                if (selectionMode)
                  _buildCheckIcon(checkState, allPhotoIds, ref),
                // 日头数字化（U3）：日期数字 run 走 dateNum 衬线档、计数走
                // countNum，「月/日/周X」随 bodySmall 父级走。
                Text.rich(
                  TextSpan(
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                    children: [
                      ...numeralSpans(section.dayLabel, AppType.dateNum),
                      const TextSpan(text: ' · '),
                      TextSpan(text: '$n', style: AppType.countNum),
                      const TextSpan(text: ' 张'),
                    ],
                  ),
                ),
              ],
            ),
          )
        : const SizedBox.shrink();

    // 网格模式：同一天的照片在 section 内按 3 列网格排列
    if (isGridLayout) {
      final allPhotos = section.rows.expand((r) => r.photos).toList();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 4,
            crossAxisSpacing: 4,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              for (final p in allPhotos)
                _PhotoTile(meta: p, dateLabel: _formatDateLabel(p.exifTime)),
            ],
          ),
          const SizedBox(height: 8),
        ],
      );
    }
    // 胶片模式：现有横向行
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        for (final r in section.rows) ...[
          // 散图行图间距 12（松散）/簇行 3（紧凑）——2026-10-01 用户拍板。
          _RowStrip(photos: r.photos, gap: r.clusterId == null ? 12 : 4),
          // 行间距（2026-10-01 用户拍板）：同一天内行与行隔开 8，
          // 是「哪几堆」的视觉信号——图不分大小。
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _buildCheckIcon(SectionCheckState state, List<String> photoIds, WidgetRef ref) {
    final scheme = Theme.of(ref.context).colorScheme;
    // 收敛到共享映射（B1 批）：此前与 sectionCheckIconColor 手抄双份，
    // none 态白70 在明色主题不可见——只改共享函数一处即全链生效。
    final (:icon, :color) = sectionCheckIconColor(state, scheme);

    return IconButton(
      icon: Icon(icon, color: color, size: 20),
      onPressed: () {
        toggleIds(ref, photoIds, allSelected: state == SectionCheckState.all);
      },
    );
  }
}

/// 一行横向胶片：120×120 方块；簇行图间距 4（紧凑成组），散图行 12（松散）。
class _RowStrip extends StatelessWidget {
  const _RowStrip({required this.photos, this.gap = 4});

  final List<PhotoMeta> photos;

  /// 图间距：散图行比簇行宽，体现散拍不成组。
  final double gap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 120,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        itemCount: photos.length,
        separatorBuilder: (_, _) => SizedBox(width: gap),
        itemBuilder: (context, i) => SizedBox(
          width: 120,
          height: 120,
          child: _PhotoTile(
              meta: photos[i], dateLabel: _formatDateLabel(photos[i].exifTime)),
        ),
      ),
    );
  }
}

class _GroupList extends ConsumerWidget {
  const _GroupList({required this.photos, required this.groups});

  final List<PhotoMeta> photos;
  final Map<String, List<PhotoMeta>> groups;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layout = ref.watch(albumLayoutProvider);
    final sorted = groups.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    // 全链路 sliver 虚拟化：不再 shrinkWrap + NeverScrollableScrollPhysics。
    return CustomScrollView(
      slivers: [
        // T1b：状态条钉在视口顶（11df290 热修）；回忆/相册条随内容滚走
        // （同 T1a 时间流；空库/加载态由外层 Column 兜底）。
        const PinnedHeaderSliver(child: IngestStatusBar()),
        const SliverToBoxAdapter(child: MemoriesStrip()),
        const SliverToBoxAdapter(child: AlbumsStrip()),
        for (final entry in sorted) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: SectionHeader(entry.key, count: entry.value.length),
            ),
          ),
          if (layout == AlbumLayout.staggered)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              sliver: SliverMasonryGrid.count(
                crossAxisCount: 2,
                mainAxisSpacing: 3,
                crossAxisSpacing: 3,
                itemBuilder: (context, index) => AspectRatio(
                  aspectRatio: aspectOf(entry.value[index]),
                  child: _PhotoTile(
                    meta: entry.value[index],
                    dateLabel: _formatDateLabel(entry.value[index].exifTime),
                  ),
                ),
                childCount: entry.value.length,
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: layout.gridColumns ?? 4,
                  mainAxisSpacing: 3,
                  crossAxisSpacing: 3,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _PhotoTile(
                    meta: entry.value[index],
                    dateLabel: _formatDateLabel(entry.value[index].exifTime),
                  ),
                  childCount: entry.value.length,
                ),
              ),
            ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
  }
}

class _PhotoTile extends ConsumerWidget {
  const _PhotoTile({
    required this.meta,
    required this.dateLabel,
  });

  final PhotoMeta meta;
  final String dateLabel; // 预计算的日期标签

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasGroup = meta.groupSize > 1;
    final selectionMode = ref.watch(selectionModeProvider);
    final selectedIds = ref.watch(selectedIdsProvider);
    final isSelected = selectedIds.contains(meta.id);

    return Semantics(
      label: '照片 $dateLabel${meta.fileName != null ? ' ${meta.fileName}' : ''}${hasGroup ? '，${meta.groupSize} 张相似' : ''}',
      button: true,
      child: Hero(
        tag: 'photo-${meta.id}',
        child: InkWell(
          onTap: () {
            if (selectionMode) {
              // 选择模式下 tap 切换选中态
              _toggleSelection(ref, meta.id);
            } else {
              context.go('/photo/${Uri.encodeComponent(meta.id)}');
            }
          },
          onLongPress: () {
            HapticFeedback.selectionClick();
            if (selectionMode) {
              // 选择模式下长按切换选中态
              _toggleSelection(ref, meta.id);
            } else if (hasGroup) {
              // 非选择模式下有组则展开相似组
              _showGroupSheet(context, ref);
            } else {
              // 无组则进入选择模式
              _toggleSelection(ref, meta.id);
            }
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              PhotoImage(path: meta.thumbPath, cacheWidth: 256),
              // Task 3 dedup：共享角标（N≥2 才渲染，右下角自定位）。
              DedupBadge(count: meta.groupSize),
              // F2-1 多选：选择模式下显示勾选标记
              if (selectionMode)
                Positioned(
                  top: 4,
                  right: 4,
                  child: Icon(
                    isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                    color: isSelected ? Colors.blue : Colors.white70,
                    size: 24,
                  ),
                ),
              // T2 视频标识：中央半透明播放钮 + 左下角时长药丸
              if (meta.kind == 'video')
                VideoBadge(kind: meta.kind, durationMs: meta.durationMs),
            ],
          ),
        ),
      ),
    );
  }

  void _toggleSelection(WidgetRef ref, String id) {
    toggleIds(ref, [id], allSelected: ref.read(selectedIdsProvider).contains(id));
  }

  /// 长按展开相似组：Task 3 换用共享 [showDedupSheet]
  ///（dedup_merge 口径，与检索折叠同源；点组员复用本页点图进详情路由）。
  Future<void> _showGroupSheet(BuildContext context, WidgetRef ref) async {
    final db = await ref.read(appDatabaseProvider.future);
    if (!context.mounted) return;
    await showDedupSheet(
      context,
      db,
      meta.id,
      (pid) => context.go('/photo/${Uri.encodeComponent(pid)}'),
      onLongPressGroup: (members) {
        ref.read(selectedIdsProvider.notifier).state = members.toSet();
        ref.read(selectionModeProvider.notifier).state = true;
      },
    );
  }
}
