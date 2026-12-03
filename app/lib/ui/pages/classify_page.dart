/// 分类页第三版（2026-09-29，用户定稿"只分簇"）：三域分节簇列表——
/// 生活(c)/资料(d)/屏幕(s)，只展示 ≥2 张的簇，张数降序；散图不展示
/// （相册页月视图承载）。日记模型（时间流/频道/过滤 chip/旅行卡展示）
/// 退役；旅行卡迁相册页挂 backlog 后续处理。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'dart:io';

import '../../core/db/app_database.dart' show AppDatabase;
import '../../data/embedding/tongyi_embedding.dart';
import '../../features/agent/tool_impl_people.dart' show personLabel;
import '../../features/classify/classify_data.dart';
import '../../features/classify/cluster_controller.dart'
    show clusterControllerProvider;
import '../../features/local_mode/active_mode.dart' show ActiveMode, ActiveModePrefs;
import '../../features/pipeline/pipeline_controller.dart'
    show pipelineControllerProvider;
import '../../features/classify/cluster_service.dart' show dissolveCluster;
import '../../features/events/event_index_service.dart';
import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestPhase, ingestControllerProvider, libraryVersionProvider;
import '../tokens.dart';
import '../widgets/dedup_badge.dart' show DedupBadge, showDedupSheet;
import '../widgets/empty_state.dart';
import '../widgets/media_card.dart' show ListMediaCard;
import '../widgets/member_grid_sheet.dart' show showMemberSheet;
import '../widgets/photo_detail_context.dart';
import '../widgets/photo_image.dart';
import '../widgets/rename_person_dialog.dart';
import '../widgets/section_header.dart' show SectionHeader, CountPill;
import '../widgets/skeletons.dart' show SkeletonCardList;

/// 三域分节视图模型（db 现实数据；测试 override）。
/// 单次 JOIN 查询 + 软删过滤，万级库加载优化（P1-18）。
final classifySectionsProvider =
    FutureProvider.autoDispose<List<ClassifySection>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);

  // 单次 SQL JOIN 拉取 photo_cluster + photo_meta + photo_tag
  // 过滤已软删的照片（deleted = 0）
  final rows = db.db.select('''
    SELECT
      pc.photo_id, pc.cluster_id,
      pm.thumb_path,
      COALESCE(pt.main_tag, 7) as main_tag
    FROM photo_cluster pc
    LEFT JOIN photo_meta pm ON pc.photo_id = pm.id
    LEFT JOIN photo_tag pt ON pc.photo_id = pt.photo_id
    WHERE pm.deleted = 0
  ''');

  final membersOf = <String, List<String>>{};
  final thumbOf = <String, String>{};
  final tagOf = <String, int>{};

  for (final r in rows) {
    final photoId = r['photo_id'] as String;
    final clusterId = r['cluster_id'] as String;
    membersOf.putIfAbsent(clusterId, () => []).add(photoId);
    if (r['thumb_path'] != null) {
      thumbOf[photoId] = r['thumb_path'] as String;
    }
    tagOf[photoId] = r['main_tag'] as int;
  }

  return buildClassifySections(
    clusters: db.clusterDao.listAll(),
    membersOf: membersOf,
    thumbOf: thumbOf,
    tagOf: tagOf,
    repOf: db.clusterDao.loadRepMap(),
    skipMap: db.dedupMerge.loadSkipMap(),
    groupsByKeep: db.dedupMerge.loadGroupsByKeep(),
  );
});

/// 人物横滑栏数据（2026-10-18；v7 展示过滤 2026-10-20）：有存活照片且至少一张正脸
/// （eye_ratio ≥ 0.22）的人物，按规模降序取前 12。纯侧/背人物不进横滑栏。
/// 展示过滤=livePersons+size>=2（单例不入栏）；加载 walk 共享于
/// classify_data.loadPersonCards（people_page.allPeopleProvider 同款不 cap）。
final peopleProvider =
    FutureProvider.autoDispose<List<PersonCardData>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return loadPersonCards(db, limit: 12);
});

/// 全部存活人物总数（不 cap 12，展示过滤=livePersons+size>=2——用于溢出 chip 判断）。
final totalPeopleCountProvider = FutureProvider.autoDispose<int>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.faceDao.displayPersons().length;
});

/// 收藏计数（F1 收藏 MVP）。
final favoritesCountProvider = FutureProvider.autoDispose<int>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.photoMeta.favoritesCount();
});

/// 展示档位唯一真源：ActiveModePrefs.displayCurrent（只读，不触发出站）。
/// 独立 provider 便于 widget 测试注入本地/云端两分支。
final classifyDisplayModeProvider =
    FutureProvider<ActiveMode>((ref) => ActiveModePrefs.displayCurrent());

class ClassifyPage extends ConsumerStatefulWidget {
  const ClassifyPage({super.key});

  @override
  ConsumerState<ClassifyPage> createState() => _ClassifyPageState();
}

class _ClassifyPageState extends ConsumerState<ClassifyPage> {
  bool _otherExpanded = false;

  // R2-9 组长按选择合并：页级选择态（镜像相册页多选 idiom，仅选簇卡）。
  bool _clusterSelectMode = false;
  final Set<String> _selectedClusters = {};

  void _enterClusterSelection(String clusterId) {
    setState(() {
      _clusterSelectMode = true;
      _selectedClusters.add(clusterId);
    });
  }

  void _toggleClusterSelection(String clusterId) {
    setState(() {
      if (!_selectedClusters.remove(clusterId)) _selectedClusters.add(clusterId);
    });
  }

  void _exitClusterSelection() {
    setState(() {
      _clusterSelectMode = false;
      _selectedClusters.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(classifySectionsProvider);
    return PopScope(
      canPop: !_clusterSelectMode,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_clusterSelectMode) _exitClusterSelection();
      },
      child: Scaffold(
      appBar: _clusterSelectMode
          ? AppBar(
              title: Text('已选 ${_selectedClusters.length} 组'),
              leading: IconButton(
                icon: const Icon(Icons.close),
                tooltip: '退出选择',
                onPressed: _exitClusterSelection,
              ),
              actions: [
                TextButton(
                  onPressed: _selectedClusters.length == 2
                      ? () => _showMergeDialog(context)
                      : null,
                  child: const Text('合并'),
                ),
              ],
            )
          : AppBar(title: const Text('分类')),
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(classifySectionsProvider);
          await ref.read(classifySectionsProvider.future);
        },
        child: async.when(
          skipLoadingOnReload: true,
          loading: () => const SkeletonCardList(),
          error: (e, _) {
            // B1/B2 批：裸异常不上屏，改友好文案 + 显式重试；
            // 原始异常转 debugPrint（logcat 通道）。
            debugPrint('[classify] sections 读取失败: $e');
            return ListView(
              children: [
                const SizedBox(height: 96),
                EmptyState(
                  icon: Icons.error_outline,
                  title: '读取失败',
                  body: '分类数据暂时读不出来，请重试。',
                  actionLabel: '重试',
                  onAction: () => ref.invalidate(classifySectionsProvider),
                ),
              ],
            );
          },
          data: (sections) {
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Consumer(builder: (context, ref, _) {
                    final clusterState = ref.watch(clusterControllerProvider);
                    final error = clusterState.error;
                    if (error == null || clusterState.running) {
                      return const SizedBox.shrink();
                    }
                    final mode = ref.watch(classifyDisplayModeProvider).valueOrNull;
                    final isLocal = mode == ActiveMode.local;
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Row(children: [
                        Expanded(child: Text(error)),
                        if (!isLocal)
                          Semantics(
                            button: true,
                            child: TextButton(
                              onPressed: () {
                                ref.read(clusterControllerProvider.notifier)
                                    .clearError();
                                ref.read(pipelineControllerProvider.notifier)
                                    .requestManualRetry();
                              },
                              child: const Text('重试整理'),
                            ),
                          ),
                      ]),
                    );
                  }),
                ),
                SliverToBoxAdapter(
                  child: Consumer(builder: (context, ref, _) {
                    final people = ref.watch(peopleProvider).valueOrNull ?? [];
                    final total = ref.watch(totalPeopleCountProvider).valueOrNull ?? 0;
                    if (people.isEmpty) return const SizedBox.shrink();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                          child: Text('人物',
                              style: Theme.of(context).textTheme.titleMedium),
                        ),
                        SizedBox(
                          height: 118,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            padding:
                                const EdgeInsets.symmetric(horizontal: 16),
                            itemCount: people.length + (total > 12 ? 1 : 0),
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 12),
                            itemBuilder: (context, i) {
                              if (i < people.length) {
                                return _PersonAvatar(person: people[i]);
                              }
                              // 溢出 chip
                              return _AllPeopleChip(total: total);
                            },
                          ),
                        ),
                      ],
                    );
                  }),
                ),
                // Task 5: 收藏伪相册入口（仿人物横滑栏先例）
                SliverToBoxAdapter(
                  child: Consumer(builder: (context, ref, _) {
                    final count = ref.watch(favoritesCountProvider).valueOrNull ?? 0;
                    // 首行不给空壳入口：没有收藏就不出卡（加载中同样不出）。
                    if (count == 0) return const SizedBox.shrink();
                    return ListMediaCard(
                      title: '我的收藏',
                      pill: '$count 张',
                      trailing: const Icon(Icons.favorite, color: Colors.red),
                      onTap: () async {
                        final db = await ref.read(appDatabaseProvider.future);
                        final favs = db.photoMeta.listFavorites();
                        if (context.mounted) {
                          showMemberSheet(
                            context,
                            title: '我的收藏',
                            subtitle: '$count 张',
                            photoIds: favs.map((m) => m.id).toList(),
                            photoRoutePrefix: '/photo',
                          );
                        }
                      },
                    );
                  }),
                ),
                if (sections.isEmpty)
                  const SliverFillRemaining(
                    child: Center(child: Text('暂无分组——扫描入库后管线自动聚类')),
                  )
                else
                  for (final s in sections) ...[
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      sliver: SliverToBoxAdapter(
                        // isOther 节头仅多 InkWell+expand-icon 包装（可点开合），
                        // 与常规节头共用 SliverPadding+SliverToBoxAdapter+SectionHeader 骨架。
                        child: s.isOther
                            ? InkWell(
                                onTap: () => setState(
                                    () => _otherExpanded = !_otherExpanded),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: SectionHeader(s.title,
                                          count: s.entries.length),
                                    ),
                                    Icon(
                                      _otherExpanded
                                          ? Icons.expand_less
                                          : Icons.expand_more,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ],
                                ),
                              )
                            : SectionHeader(s.title, count: s.entries.length),
                      ),
                    ),
                    if (!s.isOther || _otherExpanded)
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        sliver: SliverList.builder(
                          itemCount: s.entries.length,
                          itemBuilder: (context, i) {
                            final entry = s.entries[i];
                            return _ClusterCard(
                              entry: entry,
                              selectMode: _clusterSelectMode,
                              selected: _selectedClusters
                                  .contains(entry.clusterId),
                              onLongPress: _clusterSelectMode
                                  ? () => _toggleClusterSelection(
                                      entry.clusterId)
                                  : () => _enterClusterSelection(
                                      entry.clusterId),
                              onSelectToggle: () =>
                                  _toggleClusterSelection(entry.clusterId),
                            );
                          },
                        ),
                      ),
                  ],
                const SliverToBoxAdapter(child: SizedBox(height: 16)),
              ],
            );
          },
        ),
      ),
      ),
    );
  }

  /// R2-9：两组合并对话框——「不可撤销」披露 + 保留名二选一
  ///（默认=成员多的组）。确认后 #177 存在性复查，缺失提示刷新零写库。
  Future<void> _showMergeDialog(BuildContext context) async {
    final sections = ref.read(classifySectionsProvider).valueOrNull ??
        const <ClassifySection>[];
    final picked = [
      for (final s in sections)
        for (final e in s.entries)
          if (_selectedClusters.contains(e.clusterId)) e,
    ];
    if (picked.length != 2) return;
    // 默认保留=成员多的组（平手取列表序前者）；drop 随换选实时重算，
    // 预先定死会在「换选保留名」后出现 keep==drop 自合并。
    var keep = picked[0].count >= picked[1].count ? picked[0] : picked[1];
    ClassifyEntry dropOf(ClassifyEntry keepEntry) =>
        picked.firstWhere((e) => e.clusterId != keepEntry.clusterId);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('合并分组'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('把「${dropOf(keep).label}」（${dropOf(keep).count} 张）并入保留组，'
                  '两组照片将归入保留组，合并后不可撤销。'),
              const SizedBox(height: 12),
              Text('保留组名',
                  style: Theme.of(ctx).textTheme.labelMedium),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                children: [
                  for (final e in picked)
                    ChoiceChip(
                      label: Text('${e.label}（${e.count} 张）'),
                      selected: identical(keep, e),
                      onSelected: (_) =>
                          setDialogState(() => keep = e),
                    ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定合并'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return;

    final drop = dropOf(keep);
    final db = await ref.read(appDatabaseProvider.future);
    // #177 存在性复查：确认时两组 cid 仍存在；缺失提示刷新重试，零写库。
    final liveCids = {for (final c in db.clusterDao.listAll()) c.clusterId};
    if (!liveCids.contains(keep.clusterId) ||
        !liveCids.contains(drop.clusterId)) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('分组已变化，请刷新后重试')),
        );
      }
      return;
    }
    try {
      db.clusterDao.mergeClusters(keep.clusterId, [drop.clusterId]);
    } catch (e) {
      // 裸异常不上屏，改友好文案；原文进 logcat（B1 批惯例）。
      debugPrint('[classify] 合并失败: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('合并失败，请稍后重试')),
        );
      }
      return;
    }
    ref.invalidate(classifySectionsProvider);
    ref.read(libraryVersionProvider.notifier).bump();
    _exitClusterSelection();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已合并')),
      );
    }
  }
}

/// 簇卡：标题 + 「N 张」 + ≤4 缩略图（dedup 折叠带角标，keep 长按组展开）。
/// 卡点按 → 成员网格 Sheet；长按进页级组选择态（R2-9）。
class _ClusterCard extends ConsumerWidget {
  const _ClusterCard({
    required this.entry,
    this.selectMode = false,
    this.selected = false,
    this.onLongPress,
    this.onSelectToggle,
  });

  final ClassifyEntry entry;

  /// R2-9：选择态参数——tap 切换选中、长按由页级回调（进选择态/切换）。
  final bool selectMode;
  final bool selected;
  final VoidCallback? onLongPress;
  final VoidCallback? onSelectToggle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    final width = MediaQuery.sizeOf(context).width;
    final card = width < 430
        ? _buildNarrow(context, db, ref)
        // B1 批：菜单钮不再 Positioned 叠在卡上（宽布局压缩略图右上角、
        // 窄布局压 CountPill）——收进 trailing 槽位排在缩略图条之后。
        : ListMediaCard(
            title: entry.label,
            pill: '${entry.count} 张',
            trailing: entry.thumbs.isEmpty
                ? _buildMenuButton(context, ref)
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    _thumbs(context, db),
                    const SizedBox(width: 8),
                    _buildMenuButton(context, ref),
                  ]),
            onTap: selectMode ? onSelectToggle : _onTap(context, ref),
          );
    // 非选择态零变化；选择态=长按手势 + 选中描边（镜像相册页多选 idiom）。
    if (!selectMode && onLongPress == null) return card;
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onLongPress: onLongPress,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.l),
          border: Border.all(
            color: selected ? scheme.primary : Colors.transparent,
            width: 2,
          ),
        ),
        child: card,
      ),
    );
  }

  VoidCallback _onTap(BuildContext context, WidgetRef ref) => () => showMemberSheet(
        context,
        title: entry.label,
        subtitle: '${entry.count} 张',
        photoIds: entry.memberIds,
        clusterId: entry.clusterId,
        onRefresh: () => ref.invalidate(classifySectionsProvider),
      );

  Widget _buildMenuButton(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: '更多操作',
      child: Semantics(
        label: '更多操作',
        button: true,
        child: Material(
          color: scheme.surfaceContainerLow.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => _showActionSheet(context, ref),
            child: const SizedBox(
              width: 32,
              height: 32,
              child: Icon(Icons.more_vert, size: 20),
            ),
          ),
        ),
      ),
    );
  }

  void _showActionSheet(BuildContext context, WidgetRef ref) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('重命名'),
              onTap: () {
                Navigator.pop(ctx);
                _showRenameDialog(context, ref);
              },
            ),
            ListTile(
              leading: const Icon(Icons.grid_view),
              title: const Text('查看成员'),
              onTap: () {
                Navigator.pop(ctx);
                showMemberSheet(
                  context,
                  title: entry.label,
                  subtitle: '${entry.count} 张',
                  photoIds: entry.memberIds,
                  clusterId: entry.clusterId,
                  onRefresh: () => ref.invalidate(classifySectionsProvider),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.call_split),
              title: const Text('解除分组'),
              onTap: () {
                Navigator.pop(ctx);
                _showDissolveDialog(context, ref);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showRenameDialog(BuildContext context, WidgetRef ref) {
    final ctrl = TextEditingController(text: entry.label);
    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名分组'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入分组名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          // B1 批：空名禁用确定钮（照 rename_person_dialog 先例；
          // 此前空白点确定=静默 no-op 零反馈）。
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: ctrl,
            builder: (context, value, _) => FilledButton(
              onPressed: value.text.trim().isEmpty
                  ? null
                  : () => Navigator.pop(ctx, true),
              child: const Text('确定'),
            ),
          ),
        ],
      ),
    ).then((confirmed) async {
      if (confirmed != true) return;
      final newName = ctrl.text.trim();
      final db = await ref.read(appDatabaseProvider.future);
      db.clusterDao.setName(entry.clusterId, newName, nameSrc: 'user');
      ref.invalidate(classifySectionsProvider);
    });
  }

  void _showDissolveDialog(BuildContext context, WidgetRef ref) {
    final ingestState = ref.watch(ingestControllerProvider);
    final clusterState = ref.watch(clusterControllerProvider);

    // 忙碌时禁用（扫描/聚类中）
    if (ingestState.phase == IngestPhase.scanning || clusterState.running) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('正在扫描或聚类，请稍后再试')),
      );
      return;
    }

    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('解除分组'),
        content: Text('此组有 ${entry.count} 张照片，解除后照片不会消失，将各自归入「其他」（单张未分组），时间线不变。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定解除'),
          ),
        ],
      ),
    ).then((confirmed) async {
      try {
        if (confirmed != true) return;

        final db = await ref.read(appDatabaseProvider.future);
        // #76/#107/#133/#261/#262：await 后校验上下文，防止并发拆散竞态。
        // #261：entry.count 是快照，实际成员数可能已变；dissolveCluster 会返回真实拆散数。
        // #262：mounted 守卫防止 widget 已卸载后仍操作。
        if (!context.mounted) return;

        final memberCount = dissolveCluster(clusterId: entry.clusterId, db: db);

        if (memberCount > 0) {
          // 触发事件索引重建（与 debug 链同路径）
          // #263：客户端用完即释放，防止 Dio 实例泄漏。
          final embedder = TongyiEmbeddingClient();
          try {
            await EventIndexService(db, embedder).rebuild();
            debugPrint('[album-dissolve] evtidx 重建完成');
          } catch (e) {
            debugPrint('[album-dissolve] evtidx 重建失败: $e');
          } finally {
            embedder.dispose();
          }

          ref.invalidate(classifySectionsProvider);
        }
      } catch (e) {
        // #308：捕获异常并提示用户，防止静默失败。
        debugPrint('[album-dissolve] 解除分组失败: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('解除分组失败，请稍后重试')),
          );
        }
      }
    });
  }

  /// 窄屏纵向布局：标题+pill+菜单钮同行，缩略图条整行换到下方。
  /// B1 批：菜单钮收进标题行尾（此前 Positioned 叠在标题/CountPill 上）。
  Widget _buildNarrow(BuildContext context, AppDatabase? db, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.l),
        onTap: selectMode ? onSelectToggle : _onTap(context, ref),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(AppRadius.l),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.2),
              width: 0.5,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      entry.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600)
                    ),
                  ),
                  const SizedBox(width: 8),
                  CountPill('${entry.count} 张'),
                  const SizedBox(width: 8),
                  _buildMenuButton(context, ref),
                ],
              ),
              if (entry.thumbs.isNotEmpty) ...[
                const SizedBox(height: 8),
                _thumbs(context, db),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _thumbs(BuildContext context, AppDatabase? db) {
    if (entry.thumbs.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: 60,
      width: entry.thumbs.length * 66.0,
      child: Row(
        children: [
          for (final t in entry.thumbs)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: GestureDetector(
                onLongPress: db != null && t.count >= 2
                    ? () => showDedupSheet(
                          context,
                          db,
                          t.pid,
                          (pid) {
                            // R2-3：dedup 组入口点图也带组内列表上下文
                            //（keep + 组员，与 dedup_badge 同源同值）。
                            final members = <String>[
                              t.pid,
                              ...?db.dedupMerge.loadGroupsByKeep()[t.pid],
                            ];
                            final idx = members.indexOf(pid);
                            context.push(
                              '/classify/photo/${Uri.encodeComponent(pid)}',
                              extra: PhotoDetailContext(
                                ids: members,
                                initialIndex: idx < 0 ? 0 : idx,
                              ),
                            );
                          },
                        )
                    : null,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.s),
                  child: SizedBox(
                    width: 60,
                    height: 60,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        PhotoImage(path: t.path, cacheWidth: 128, borderRadius: AppRadius.xs),
                        DedupBadge(count: t.count),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PersonAvatar extends ConsumerWidget {
  const _PersonAvatar({required this.person});
  final PersonCardData person;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final label = personLabel(person.id, person.name); // K2：未命名=「人物N」，与助手称呼一致
    // button 语义（B1 批）：裸 GestureDetector 无 button 角色可达性缺口。
    return Semantics(
      button: true,
      child: GestureDetector(
        onTap: () => showMemberSheet(
          context,
          title: label,
          subtitle: '${person.photoIds.length} 张照片',
          photoIds: person.photoIds,
          personId: person.id,
          personName: person.name,
          onRefresh: () => ref.invalidate(peopleProvider),
        ),
        onLongPress: () => showRenamePersonDialog(
            context, ref, person.id, person.name,
            onRenamed: () => ref.invalidate(peopleProvider)),
        child: SizedBox(
          width: 72,
          child: Column(children: [
            ClipOval(
              child: SizedBox(
                width: 64,
                height: 64,
                // s9 定案：封面解码未完成首帧前整格空白——frameBuilder 在
                // 首帧到达前渲染占位；existsSync 逐帧磁盘 IO 移除（缺文件
                // 由 errorBuilder 兜底，属重复防御）。
                child: person.coverPath != null
                    ? Image.file(
                        File(person.coverPath!),
                        fit: BoxFit.cover,
                        frameBuilder: (context, child, frame, wasSync) =>
                            frame == null
                                ? const _PersonPlaceholder()
                                : child,
                        errorBuilder: (context, error, stackTrace) =>
                            const _PersonPlaceholder())
                    : const _PersonPlaceholder(),
              ),
            ),
            const SizedBox(height: 4),
            Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall),
          ]),
        ),
      ),
    );
  }
}

class _AllPeopleChip extends StatelessWidget {
  const _AllPeopleChip({required this.total});
  final int total;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        child: GestureDetector(
          onTap: () => context.push('/classify/people'),
          child: SizedBox(
            width: 72,
            child: Column(children: [
              ClipOval(
                child: Container(
                  width: 64,
                  height: 64,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: Center(
                    child: Text('$total',
                        style: Theme.of(context).textTheme.titleMedium),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text('查看全部',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall),
            ]),
          ),
        ),
      );
}

class _PersonPlaceholder extends StatelessWidget {
  const _PersonPlaceholder();
  @override
  Widget build(BuildContext context) => Container(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: const Icon(Icons.person, size: 32),
      );
}
