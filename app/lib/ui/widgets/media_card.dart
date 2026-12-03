/// 列表媒体卡：事件卡/簇卡统一视觉（标题 + pill + 右侧缩略图条）。
/// 替代此前结构全同的 _EventCard/_ClusterCard 两份手抄。
library;

import 'package:flutter/material.dart';

import 'section_header.dart' show CountPill;
import '../tokens.dart';

class ListMediaCard extends StatelessWidget {
  const ListMediaCard({
    super.key,
    required this.title,
    required this.pill,
    this.trailing,
    this.dimmed = false,
    this.onTap,
  });

  final String title;
  final String pill;
  final Widget? trailing;
  final bool dimmed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.l),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: dimmed
                ? scheme.surfaceContainerLowest
                : scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(AppRadius.l),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.2),
              width: 0.5,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: dimmed ? scheme.outline : null),
                    ),
                    const SizedBox(height: 6),
                    CountPill(pill, dimmed: dimmed),
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 12),
                trailing!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
