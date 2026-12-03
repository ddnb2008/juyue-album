import 'package:flutter/material.dart';

import '../../features/pipeline/pipeline_controller.dart';
import '../tokens.dart';
import 'section_header.dart' show numeralSpans;

/// 管线运行进度条（2026-09-13）：stage 中文名 + 待处理数。
/// 长 stage（OCR/打标几百张几分钟）无前台反馈会被当成卡死。
/// 2026-11-08 首开修复：私有标签表并入 kStageLabels 单真源，未知/空 slug
/// 一律「整理」，不再泄漏技术英文代号。
class PipelineBanner extends StatelessWidget {
  const PipelineBanner({super.key, required this.stage, required this.pending});

  final String stage;
  final int pending;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final name = pipelineStageLabel(stage) ?? '整理';
    return Container(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 8,
        bottom: 8 + MediaQuery.paddingOf(context).bottom,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [scheme.primary, scheme.primary.withValues(alpha: 0.8)],
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: scheme.onPrimary,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '$name中…',
            style: Theme.of(context)
                .textTheme
                .labelMedium
                ?.copyWith(fontSize: 13, color: scheme.onPrimary),
          ),
          const Spacer(),
          Text.rich(
            TextSpan(
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onPrimary.withValues(alpha: 0.8)),
              children: numeralSpans(
                  pending > 0 ? '$pending 张' : '', AppType.countNum),
            ),
          ),
        ],
      ),
    );
  }
}

/// 管线失败条（2026-11-10 T10/E34）：error 态此前无任何 UI，横幅静默消失，
/// 用户以为整理完成；照片实际停在半截。给一行中文 + 重试钮。
class PipelineErrorBanner extends StatelessWidget {
  const PipelineErrorBanner({
    super.key,
    required this.stage,
    required this.onRetry,
    this.error,
    this.retryQueued = false,
  });

  final String stage;
  final VoidCallback onRetry;
  /// 扫描中已排队手动重试：反馈文案与按钮状态据此切换。
  final bool retryQueued;

  /// 失败原因/暂停原因原文（可选）。说谎镜 F2（2026-11-10）：此前只渲染
  /// 「X失败」，而修好的指引恰恰写在异常文本里（如「模型文件不完整…请在
  /// 设置中重新下载」「已暂停：充电并连接 Wi-Fi 后自动继续」）——用户在
  /// 界面上任何地方都读不到，等于没告诉。
  ///
  /// 只展示中文原文：英文异常串（DioException/StateError 英文消息）属于
  /// 技术噪声，与 A-M2「release 分支不贴异常原文」同一准则，由
  /// [userFacingPipelineError] 过滤。
  final String? error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final name = pipelineStageLabel(stage) ?? '整理';
    return Container(
      padding: EdgeInsets.only(
        left: 16,
        right: 4,
        top: 8,
        bottom: 8 + MediaQuery.paddingOf(context).bottom,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [scheme.error, scheme.error.withValues(alpha: 0.8)],
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 16, color: scheme.onError),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '$name失败',
                  style: Theme.of(context)
                      .textTheme
                      .labelMedium
                      ?.copyWith(fontSize: 13, color: scheme.onError),
                ),
                if (retryQueued)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text('扫描结束后将自动重试',
                        style: TextStyle(
                          color: scheme.onError.withValues(alpha: 0.85),
                          fontSize: 11,
                        )),
                  )
                else if (userFacingPipelineError(error) != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      userFacingPipelineError(error)!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onError.withValues(alpha: 0.85),
                        fontSize: 11,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          TextButton(
            onPressed: retryQueued ? null : onRetry,
            style: TextButton.styleFrom(foregroundColor: scheme.onError),
            child: Text(retryQueued ? '已排队' : '重试'),
          ),
        ],
      ),
    );
  }
}

/// 管线错误原文的用户可见过滤：只放行含中日韩字符的消息（我方文案全中文），
/// 英文技术异常（DioException/StateError 英文原文）一律不出现在界面。
String? userFacingPipelineError(String? error) {
  if (error == null) return null;
  final t = error.trim();
  if (t.isEmpty) return null;
  return RegExp(r'[\u4e00-\u9fff]').hasMatch(t) ? t : null;
}
