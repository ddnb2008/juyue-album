/// 通用「成员网格」BottomSheet（2026-09-29 分类页第三版）：分类页簇卡/事件卡共用。
/// 点格 push 照片查看器（push 而非 go：保留返回栈，返回回宿主 Sheet）。
/// [photoRoutePrefix] 为宿主页照片详情路由前缀（默认分类页）。
/// 人物上下文下（personId/personName 非空）：长按成员 → 移出确认对话框。
/// 簇上下文下（clusterId 非空）：长按成员 → 移出本组菜单（T2，2026-11-03）。
/// 多选批量（T3，2026-11-03）：长按进多选模式，底部操作栏批量移出/移动到。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/db/cluster_dao.dart';
import '../../features/agent/tool_impl_people.dart' show ensureUnassignedPerson;
import '../../features/classify/cluster_service.dart'
    show movePhotoToNewSingleton, recomputeCentroid;
import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, ingestControllerProvider, IngestPhase;
import 'photo_detail_context.dart';
import 'photo_image.dart' show PhotoImage;
import 'rename_person_dialog.dart' show showRenamePersonDialog;

Future<void> showMemberSheet(
  BuildContext context, {
  required String title,
  required String subtitle,
  required List<String> photoIds,
  String photoRoutePrefix = '/classify/photo',
  String? personId,
  String? personName,
  String? clusterId,
  VoidCallback? onRefresh,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => MemberGridSheet(
      title: title,
      subtitle: subtitle,
      photoIds: photoIds,
      photoRoutePrefix: photoRoutePrefix,
      personId: personId,
      personName: personName,
      clusterId: clusterId,
      onRefresh: onRefresh,
    ),
  );
}

/// 成员照片网格 BottomSheet：点格跳照片查看器。
class MemberGridSheet extends ConsumerStatefulWidget {
  const MemberGridSheet({
    super.key,
    required this.title,
    required this.subtitle,
    required this.photoIds,
    this.photoRoutePrefix = '/classify/photo',
    this.personId,
    this.personName,
    this.clusterId,
    this.onRefresh,
  });

  final String title;
  final String subtitle;
  final List<String> photoIds;
  final String photoRoutePrefix;
  final String? personId;
  final String? personName;
  final String? clusterId;
  final VoidCallback? onRefresh;

  @override
  ConsumerState<MemberGridSheet> createState() => _MemberGridSheetState();
}

class _MemberGridSheetState extends ConsumerState<MemberGridSheet> {
  /// 多选模式标志
  bool _multiSelectMode = false;

  /// 选中的照片 id 集合
  final Set<String> _selectedIds = {};

  void _toggleSelection(String photoId) {
    setState(() {
      if (_selectedIds.contains(photoId)) {
        _selectedIds.remove(photoId);
        if (_selectedIds.isEmpty) {
          _multiSelectMode = false;
        }
      } else {
        _selectedIds.add(photoId);
      }
    });
  }

  void _enterMultiSelect(String photoId) {
    setState(() {
      _multiSelectMode = true;
      _selectedIds.add(photoId);
    });
  }

  void _exitMultiSelect() {
    setState(() {
      _multiSelectMode = false;
      _selectedIds.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.of(context).size.height * 0.72;
    return Stack(
      children: [
        SizedBox(
          height: height,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.title,
                        style: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700)),
                    Text(widget.subtitle,
                        style: Theme.of(context).textTheme.bodySmall),
                  ],
                ),
              ),
              Expanded(
                child: GridView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 4,
                    crossAxisSpacing: 4,
                  ),
                  itemCount: widget.photoIds.length,
                  itemBuilder: (context, i) {
                    final pid = widget.photoIds[i];
                    return _MemberTile(
                      photoId: pid,
                      photoRoutePrefix: widget.photoRoutePrefix,
                      personId: widget.personId,
                      personName: widget.personName,
                      clusterId: widget.clusterId,
                      photoIds: widget.photoIds,
                      onRefresh: widget.onRefresh,
                      multiSelectMode: _multiSelectMode,
                      selected: _selectedIds.contains(pid),
                      onToggleSelection: () => _toggleSelection(pid),
                      onEnterMultiSelect: () => _enterMultiSelect(pid),
                    );
                  },
                ),
              ),
              if (widget.personId != null)
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => showRenamePersonDialog(
                          context, ref, widget.personId!, widget.personName,
                          onRenamed: widget.onRefresh,
                        ),
                        icon: const Icon(Icons.edit_outlined),
                        label: const Text('起名'),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (_multiSelectMode && widget.clusterId != null)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: _MultiSelectActionBar(
              selectedCount: _selectedIds.length,
              onMoveOut: () => _batchMoveOut(context),
              onMoveTo: () => _showClusterPicker(context),
              onCancel: _exitMultiSelect,
            ),
          ),
      ],
    );
  }

  void _batchMoveOut(BuildContext context) async {
    final db = ref.read(appDatabaseProvider).valueOrNull;
    if (db == null) return;

    final selectedList = _selectedIds.toList();
    final count = selectedList.length;

    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('移出照片？'),
        content: Text('把 $count 张照片移出该分类？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    var successCount = 0;

    try {
      for (final photoId in selectedList) {
        final result = movePhotoToNewSingleton(photoId: photoId, db: db);
        if (result != null) successCount++;
      }

      if (mounted) {
        Navigator.pop(this.context);
        widget.onRefresh?.call();
        ScaffoldMessenger.of(this.context).showSnackBar(
          SnackBar(content: Text('已移出 $successCount 张照片到「其他」')),
        );
      }
    } catch (e) {
      // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
      debugPrint('[member-sheet] 批量移出失败: $e');
      if (mounted) {
        ScaffoldMessenger.of(this.context).showSnackBar(
          const SnackBar(content: Text('批量移出失败，请稍后重试')),
        );
      }
    }
  }

  void _showClusterPicker(BuildContext context) {
    final db = ref.read(appDatabaseProvider).valueOrNull;
    if (db == null) return;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _ClusterPickerSheet(
        currentClusterId: widget.clusterId!,
        onSelected: (targetCid) async {
          Navigator.pop(ctx);

          final selectedList = _selectedIds.toList();
          var successCount = 0;

          try {
            for (final photoId in selectedList) {
              final dao = ClusterDao(db.db);
              dao.reassignPhoto(photoId, targetCid);
              successCount++;
            }

            // 重算两端质心
            recomputeCentroid(db: db, cid: widget.clusterId!);
            recomputeCentroid(db: db, cid: targetCid);

            if (!mounted) return;
            // Use State's context instead of parameter
            Navigator.pop(this.context);
            widget.onRefresh?.call();
            if (!mounted) return;
            ScaffoldMessenger.of(this.context).showSnackBar(
              SnackBar(content: Text('已移动 $successCount 张照片')),
            );
          } catch (e) {
            // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
            debugPrint('[member-sheet] 批量移动失败: $e');
            if (!mounted) return;
            ScaffoldMessenger.of(this.context).showSnackBar(
              const SnackBar(content: Text('批量移动失败，请稍后重试')),
            );
          }
        },
      ),
    );
  }

}

class _MemberTile extends ConsumerWidget {
  const _MemberTile({
    required this.photoId,
    required this.photoRoutePrefix,
    this.personId,
    this.personName,
    this.clusterId,
    this.photoIds,
    this.onRefresh,
    this.multiSelectMode = false,
    this.selected = false,
    required this.onToggleSelection,
    required this.onEnterMultiSelect,
  });

  final String photoId;
  final String photoRoutePrefix;
  final String? personId;
  final String? personName;
  final String? clusterId;
  final List<String>? photoIds;
  final VoidCallback? onRefresh;
  final bool multiSelectMode;
  final bool selected;
  final VoidCallback onToggleSelection;
  final VoidCallback onEnterMultiSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    final m = db?.photoMeta.findById(photoId);

    return InkWell(
      onTap: multiSelectMode
          ? onToggleSelection
          : () {
              // R2-3：push 附源列表上下文，查看器左右滑在本 sheet 列表内循环。
              final ids = photoIds ?? [photoId];
              final idx = ids.indexOf(photoId);
              context.push(
                '$photoRoutePrefix/${Uri.encodeComponent(photoId)}',
                extra: PhotoDetailContext(
                  ids: ids,
                  initialIndex: idx < 0 ? 0 : idx,
                ),
              );
            },
      onLongPress: (personId != null && personName != null)
          ? () => _showRemoveDialog(context, ref)
          : (clusterId != null && !multiSelectMode)
              ? () => _showClusterMenu(context, ref)
              : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          PhotoImage(path: m?.thumbPath, cacheWidth: 256),
          if (multiSelectMode)
            Container(
              color: selected ? Colors.black54 : Colors.transparent,
              child: selected
                  ? const Center(
                      child: Icon(Icons.check_circle, color: Colors.white, size: 48),
                    )
                  : null,
            ),
        ],
      ),
    );
  }

  void _showClusterMenu(BuildContext context, WidgetRef ref) {
    // 检查 busy 状态（扫描中禁用菜单）
    final ingestState = ref.read(ingestControllerProvider);
    if (ingestState.phase == IngestPhase.scanning) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('扫描进行中，请稍后再试')),
      );
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.remove_circle_outline),
              title: const Text('移出本组'),
              onTap: () {
                Navigator.pop(ctx);
                _executeMoveOut(context, ref);
              },
            ),
            ListTile(
              leading: const Icon(Icons.checklist),
              title: const Text('多选'),
              onTap: () {
                Navigator.pop(ctx);
                onEnterMultiSelect();
              },
            ),
          ],
        ),
      ),
    );
  }

  void _executeMoveOut(BuildContext context, WidgetRef ref) {
    final db = ref.read(appDatabaseProvider).valueOrNull;
    if (db == null || clusterId == null) return;

    try {
      final oldCid = movePhotoToNewSingleton(photoId: photoId, db: db);
      if (oldCid == null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('该照片已是单张组，无需移出')),
          );
        }
        return;
      }

      // 成功：关闭 sheet + 刷新父级 provider
      if (context.mounted) {
        Navigator.pop(context);
        onRefresh?.call();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已移出，可到「其他」中找到')),
        );
      }
    } catch (e) {
      // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
      debugPrint('[member-sheet] 移出失败: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('移出失败，请稍后重试')),
        );
      }
    }
  }

  void _showRemoveDialog(BuildContext context, WidgetRef ref) {
    // 至少保留一张
    if (photoIds == null || photoIds!.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('至少保留一张照片')),
      );
      return;
    }
    showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('移出此人物'),
        content: Text('确定把这张照片从「$personName」中移出？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确定')),
        ],
      ),
    ).then((confirmed) {
      if (confirmed != true) return;
      if (!context.mounted) return;
      final db = ref.read(appDatabaseProvider).valueOrNull;
      if (db == null || personId == null) return;
      ensureUnassignedPerson(db);
      final faces = db.faceDao
          .facesOfPerson(personId!)
          .where((f) => f.photoId == photoId)
          .toList();
      for (final f in faces) {
        db.faceDao.moveFaceToPerson(f.id, '__unassigned__');
      }
      // 重算双方 size（canonical 口径=活照片脸数 facesOfPerson，与
      // repairPersons/mergePersons 一致；照片数口径是 agent 展示专用）
      db.faceDao
          .updatePerson(personId!, size: db.faceDao.facesOfPerson(personId!).length);
      db.faceDao.updatePerson(
          '__unassigned__',
          size: db.faceDao.facesOfPerson('__unassigned__').length);
      // 关闭 sheet + invalidate parent provider
      Navigator.pop(context);
      onRefresh?.call();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已移出，可到助手对话中重新归派')),
      );
    });
  }
}

/// 多选操作栏（T3，2026-11-03）
class _MultiSelectActionBar extends StatelessWidget {
  const _MultiSelectActionBar({
    required this.selectedCount,
    required this.onMoveOut,
    required this.onMoveTo,
    required this.onCancel,
  });

  final int selectedCount;
  final VoidCallback onMoveOut;
  final VoidCallback onMoveTo;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final hasSelection = selectedCount > 0;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.1),
            blurRadius: 8,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      child: Row(
        children: [
          Text('已选 $selectedCount 张', style: Theme.of(context).textTheme.bodyMedium),
          const Spacer(),
          TextButton(
            onPressed: hasSelection ? onMoveOut : null,
            child: Text('移出 ${selectedCount > 0 ? '$selectedCount 张' : ''}'),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: hasSelection ? onMoveTo : null,
            child: const Text('移动到…'),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: onCancel,
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }
}

/// 簇选择器 BottomSheet（T3，2026-11-03）
class _ClusterPickerSheet extends ConsumerStatefulWidget {
  const _ClusterPickerSheet({
    required this.currentClusterId,
    required this.onSelected,
  });

  final String currentClusterId;
  final void Function(String targetCid) onSelected;

  @override
  ConsumerState<_ClusterPickerSheet> createState() => _ClusterPickerSheetState();
}

class _ClusterPickerSheetState extends ConsumerState<_ClusterPickerSheet> {
  String _searchQuery = '';

  @override
  Widget build(BuildContext context) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    if (db == null) return const SizedBox.shrink();

    final allClusters = db.clusterDao.listAll()
        .where((c) => c.clusterId != widget.currentClusterId && c.size > 0)
        .toList();

    final filtered = _searchQuery.isEmpty
        ? allClusters
        : allClusters.where((c) {
            final name = c.name ?? '';
            return name.toLowerCase().contains(_searchQuery.toLowerCase());
          }).toList();

    return Container(
      height: MediaQuery.of(context).size.height * 0.6,
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Text('选择目标分组', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          TextField(
            decoration: const InputDecoration(
              hintText: '搜索分组名称',
              prefixIcon: Icon(Icons.search),
              border: OutlineInputBorder(),
            ),
            onChanged: (value) => setState(() => _searchQuery = value),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: ListView.builder(
              itemCount: filtered.length,
              itemBuilder: (context, i) {
                final c = filtered[i];
                return ListTile(
                  leading: const Icon(Icons.folder),
                  title: Text(c.name ?? '未命名'),
                  subtitle: Text('${c.size} 张照片'),
                  onTap: () => widget.onSelected(c.clusterId),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}