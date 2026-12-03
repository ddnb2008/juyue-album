import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 资料库打开失败兜底屏（2026-11-10 E25）。
///
/// AppDatabase.openAt 抛 DatabaseOpenException（损坏/迁移失败/磁盘满）时，
/// 全库 provider 都会卡在 AsyncError，而此前没有任何 UI 消费它——用户只看到
/// 永不结束的转圈，既不知道原因也无从恢复。本屏给纯中文说明 + 重试入口。
/// 不依赖任何 provider/router——库坏了也必须能渲染。
class DbErrorScreen extends StatelessWidget {
  const DbErrorScreen({super.key, required this.onRetry, this.detail});

  final VoidCallback onRetry;

  /// 可选的技术细节（仅 debug 构建展示；release 不向用户抛英文堆栈）。
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 48, color: theme.colorScheme.error),
            const SizedBox(height: 16),
            Text(
              '资料库打不开',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              '资料库文件可能已损坏、被其他进程占用，或设备存储空间不足。请先确认存储空间充足后重试；如果反复出现，可联系支持。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 20),
            FilledButton(onPressed: onRetry, child: const Text('重试')),
            if (detail != null && kDebugMode) ...[
              const SizedBox(height: 16),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 160),
                child: SingleChildScrollView(
                  child: SelectableText(
                    detail!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
