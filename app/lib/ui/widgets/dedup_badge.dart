/// dedup 压缩角标（2026-09-20）：组员折叠到 keep 后的右下角计数标。
/// N>=2 才渲染；长按宿主 item 弹 [showDedupSheet] 展开组员。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/db/app_database.dart';
import '../motion.dart';
import '../tokens.dart';

class DedupBadge extends StatelessWidget {
  const DedupBadge({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    if (count < 2) return const SizedBox.shrink();
    return Positioned(
      right: 4,
      bottom: 4,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
        child: Text(
          '$count',
          style: const TextStyle(
              color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}

/// 长按弹出：组员缩略图网格（keep + members），点单张回调。
///
/// GridView 在 BottomSheet 里无界高度会崩溃，包一层 0.4 屏高的
/// SizedBox（Task 3 关键上下文修正）。
/// C16-1: 展开区域包 AnimatedSize 实现平滑高度过渡。
Future<void> showDedupSheet(
  BuildContext context,
  AppDatabase db,
  String keepId,
  void Function(String photoId) onTapPhoto, {
  void Function(List<String> memberIds)? onLongPressGroup,
}) async {
  final members = <String>[keepId, ...?db.dedupMerge.loadGroupsByKeep()[keepId]];
  final metas = <String, String?>{};
  for (final m in members) {
    metas[m] = db.photoMeta.findById(m)?.thumbPath;
  }
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => AnimatedSize(
      duration: kMotionStandard,
      curve: Curves.easeInOut,
      child: SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.4,
        child: GridView.builder(
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4, mainAxisSpacing: 8, crossAxisSpacing: 8),
          itemCount: members.length,
          itemBuilder: (ctx, i) {
            final id = members[i];
            final tp = metas[id];
            return GestureDetector(
              onTap: () {
                Navigator.pop(ctx);
                onTapPhoto(id);
              },
              onLongPress: onLongPressGroup == null
                  ? () {} // no-op: recognize long press but do nothing
                  : () {
                      HapticFeedback.selectionClick();
                      Navigator.pop(ctx);
                      onLongPressGroup(members);
                    },
              child: tp == null
                  ? const ColoredBox(color: Colors.black12)
                  : Image.file(File(tp), fit: BoxFit.cover),
            );
          },
        ),
      ),
    ),
  );
}
