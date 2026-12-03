// lib/ui/widgets/rename_person_dialog.dart
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;

/// 共享重命名对话框——classify_page 横滑栏 + people_page 列表共用。
/// 含重名检测 + 合并提案（合并不可撤）。
Future<void> showRenamePersonDialog(
    BuildContext context, WidgetRef ref, String personId, String? currentName,
    {VoidCallback? onRenamed}) async {
  final ctrl = TextEditingController(text: currentName ?? '');
  while (true) {
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名人物'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入人物名字'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => ctrl.text.trim().isEmpty
                  ? null
                  : Navigator.pop(ctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    if (confirmed != true) return;
    final newName = ctrl.text.trim();
    final db = await ref.read(appDatabaseProvider.future);
    if (!context.mounted) return;
    // 查重名
    final existing = db.faceDao
        .listPersons()
        .where((p) => p.name == newName && p.id != personId)
        .toList();
    if (existing.isNotEmpty) {
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('已有同名人物'),
          content: Text('人物「${existing.first.name}」已有 ${existing.first.size} 张照片。\n'
              '是否合并两人？（合并不可撤）'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, 'rename'),
                child: const Text('换个名字')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, 'merge'),
                child: const Text('合并两人')),
          ],
        ),
      );
      if (action == 'merge') {
        db.faceDao.mergePersons(keepId: personId, dropId: existing.first.id);
        onRenamed?.call();
        return;
      }
      // 'rename' → 继续循环，清空输入
      ctrl.clear();
      continue;
    }
    db.faceDao.setPersonName(personId, newName);
    onRenamed?.call();
    return;
  }
}
