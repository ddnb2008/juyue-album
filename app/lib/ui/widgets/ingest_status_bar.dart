import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/media/media_scanner.dart';
import '../../features/scan/ingest_controller.dart';
import '../../features/pipeline/pipeline_controller.dart';
import '../../features/enrich/enrich_controller.dart';
import '../motion.dart';

/// 扫描状态条（改版：折叠为一行，scanning 细进度条）。
///
/// 2026-10-08 ⑪修复：增量收录后短暂显示「已收录 N 张新照片」（6 秒自动收起）。
class IngestStatusBar extends ConsumerWidget {
  const IngestStatusBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ingest = ref.watch(ingestControllerProvider);
    final scheme = Theme.of(context).colorScheme;
    final scanning = ingest.phase == IngestPhase.scanning;
    final failed = ingest.phase == IngestPhase.error;
    final result = ingest.lastResult;
    // 枚举残缺是独立态：它只给「重试扫描」，绝不亮出「确认已删除」的
    // 破坏性出口（那开关归 fused=真删除超阈值的情境）。
    final partialEnumeration = result?.partialEnumeration == true;
    final cancelled = result?.cancelled == true;
    // 准备期就取消（一张未扫）且库尚为空/未查清时，仍是「首次使用」：不得
    // 用「库可能不完整」挤掉新用户引导。其余取消（含中途停下、旧结果无
    // 原因）都给续扫入口；主动取消也不是进程被杀，不冒充「上次扫描被中断」。
    final beforeStart =
        cancelled && result?.cancelCause == ScanCancelCause.cancelledBeforeStart;
    final firstUseCancelledBeforeStart =
        beforeStart && ingest.hasLibrary != true;
    final incompleteCancelBanner = cancelled && !firstUseCancelledBeforeStart;
    // T7：上次进程死在全量扫描中——可见但不运行，给「继续扫描」CTA。
    // 严格 interrupted && !scanning：新扫描开跑即隐去，绝不与进行中双报。
    final interruptedIdle = ingest.interrupted &&
        ingest.phase != IngestPhase.scanning &&
        !cancelled;
    // D-1：DB/SP 对账未完成 → 中性占位（不猜首扫/空库/0 张）。
    final unreconciled = !ingest.reconciled;
    // D-1：增量在跑但 phase 未写 scanning（_syncIncremental 只置 syncing），
    // 此前无任何 UI 消费者——「后台在扫，界面像空闲」的根因。
    // 空库改道全量扫描阶段保留全量扫描文案（不冒充增量）。
    final incrementalSync = ingest.syncing &&
        ingest.phase != IngestPhase.scanning &&
        ingest.hasLibrary != false;
    // 2026-11-21 用户反馈：backlog 欠账不再驱动常驻「继续扫描」——与启动
    // 自动管线（runIfNeeded）和顶栏重扫入口重复；欠账由管线自动消化。
    // 首扫准备期取消但库并非确认为空：回前台/重开后仍要给续扫出口。
    final firstUseCancelResume = firstUseCancelledBeforeStart &&
        ingest.hasLibrary != false;
    final pipeline = ref.watch(pipelineControllerProvider);
    final pipelineRunning = pipeline.phase == PipelinePhase.running;
    // #78：管线运行行不再只在摄入空闲时可见——扫描 done/error 相位里
    // 管线接着跑（扫完自动开整理）也要能看到进度行；scanning 除外（避免
    // 双进度打架）。error 相位整条本就因 failed 可见，这里只是让进度行
    // 同样跟上。
    final pipelineRowVisible =
        pipelineRunning && ingest.phase != IngestPhase.scanning;
    // 空闲且已同步：整条收起（原常驻「已入库 N 张」读起来像调试 HUD，
    // 重扫入口移到 AppBar 的 _RescanAction）。
    // ⑪：增量收录期间也可见。
    // P4：摄入空闲但管线运行时也可见（显示管线进度行）。
    // F4：hasLibrary 三态——null=查询中（收起不闪）、false=空库（首扫引导）、
    // true=非空库（不显示首扫 banner）。lastResult 仅在本会话扫描后设置，
    // 重启后为 null，不能再当「首次使用」判据。
    // R2-4：主行与管线行拆谓词——管线独占可见时主行整块收缩，「已入库
    // 0 张」这类过期句不再占一整行；增量>0 时主行照旧并存。
    // T3r2：本会话重扫结束（lastResult 仅会话内有效、重启为 null）且
    // unchanged>0 时主行可见，让「未变化 N 张跳过」披露真正上屏；取消/
    // 失败/中断文案在下方选择链优先，不会被本条挤掉。
    final mainRowVisible = unreconciled ||
        incrementalSync ||
        scanning ||
        failed ||
        interruptedIdle ||
        incompleteCancelBanner ||
        firstUseCancelResume ||
        ingest.hasLibrary == false ||
        (ingest.lastIncrementalCount ?? 0) > 0 ||
        (ingest.lastResult?.unchanged ?? 0) > 0;
    final visible = mainRowVisible || pipelineRowVisible;

    final String text;
    // 双轨态第二轨独立文案（非双轨恒 null → 不渲染第二 Text）。
    String? enrichTrack;
    var dualTrack = false;
    if (unreconciled) {
      text = '正在确认相册状态…';
    } else if (incrementalSync && ingest.total > 0) {
      // 2026-11-21：增量有真实新增时复用全量进度文案与计数条。
      text = '正在入库 ${ingest.done}/${ingest.total}';
    } else if (incrementalSync) {
      text = '扫描中（增量）';
    } else if (scanning && ingest.enumerating) {
      // 枚举期 total 未知：不谎报 0/0，保留原有不确定度进度条与取消钮。
      text = '正在读取相册清单…';
    } else if (scanning) {
      final pace = ingest.pace;
      // #413：done==total 时控制器会给出 0 秒余量——「剩约0秒」与满进度条
      // 同屏闪一下，收掉。
      final scanText = pace == null
          ? '正在入库 ${ingest.done}/${ingest.total}'
          : '正在入库 ${ingest.done}/${ingest.total} '
              '（${pace.$1.toStringAsFixed(1)}张/秒'
              '${pace.$2 > 0 ? ' 剩约${_fmtRemain(pace.$2)}' : ''}）';
      // Q0 双轨：扫描中与批级 enrich 并行时同屏两轨，各自独立一行——
      // 360dp 实测单行拼串（含速度后缀）要 ~570px 而 Expanded 仅 ~164dp，
      // 合并成一段必被 ellipsis 吃光第二轨（假可见）。改为独立 Text _widget_
      // 后两轨各占一行，pace 后缀在双轨态收起（线 1 仍可能微超，但被裁的
      // 只是速度括注，不是第二轨）。队列排空 P==Q 照显（诚实：已入队的
      // 全处理完了，不谎称未启用）。非扫描态/无队列替身回退单轨不变。
      final q = ingest.streamEnqueued;
      final p = ingest.streamEnriched;
      dualTrack = q != null && p != null;
      if (dualTrack) {
        enrichTrack = '边扫边处理 $p/$q';
      }
      text = dualTrack && pace != null
          ? '正在入库 ${ingest.done}/${ingest.total}'
          : scanText;
    } else if (interruptedIdle) {
      text = '上次扫描被中断';
    } else if (partialEnumeration) {
      text = '扫描不完整，请检查相册权限后重试';
    } else if (incompleteCancelBanner) {
      text = '扫描已取消，库可能不完整';
    } else if (failed) {
      text = '扫描失败：${_categoryOf(ingest.error)}';
    } else if ((ingest.lastIncrementalCount ?? 0) > 0) {
      text = '已收录 ${ingest.lastIncrementalCount} 张新照片';
    } else {
      // C3（fix round 1）：主诉场景 processed=0 时关键数字是「未变化 Y」——
      // 必须放在文案前半且压短到 360dp 可容：旧文案 intrinsic≈384.75dp
      // 超出可用宽 183.6dp，渲染只剩「本次更新 0 张 · 未…」，跳过计数
      // 全程被 ellipsis 吞掉（假可见）。
      final result0 = ingest.lastResult;
      final unchanged = result0?.unchanged ?? 0;
      text = ingest.hasLibrary == false
          ? '首次使用请先全量扫描'
          : unchanged > 0
              ? '未变化 $unchanged 张跳过，更新 ${result0!.processed} 张'
              : '已入库 ${result0?.processed ?? 0} 张';
    }

    // 沉浸模式（appBar=null）下 body 顶到屏幕上沿：避让系统状态栏，
    // 防止状态文字与时钟/电量图标叠印（真机截图确认过）。
    return AnimatedSize(
      duration: kMotionStandard,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: visible
          ? SafeArea(
              top: true,
              bottom: false,
              child: Material(
                color: scheme.surfaceContainerLow,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 条高固定 48：条内只放一句结论。三因全文与唯一出口的
                    // 指引在右侧「确认已删除」钮打开的对话框里（用户决策处）——
                    // 塞进条内结构性不可行（360dp 实测需 15 行）。
                    // R2-4：主行条件渲染——管线独占可见时整块收缩（外层
                    // AnimatedSize 平滑），「已入库 0 张」else 档不再上屏。
                    if (mainRowVisible)
                      ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(
                          children: [
                            Container(
                              width: 28,
                              height: 28,
                              decoration: BoxDecoration(
                                color: scheme.primary.withValues(alpha: 0.1),
                                shape: BoxShape.circle,
                              ),
                              child: Center(
                                child: scanning
                                    ? SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: scheme.primary,
                                        ),
                                      )
                                    : Icon(
                                        incrementalSync
                                            ? Icons.sync_outlined
                                            : Icons.cloud_done_outlined,
                                        size: 14,
                                        color: scheme.primary),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: dualTrack
                                  ? Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(text,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodyMedium
                                                ?.copyWith(
                                                    fontWeight:
                                                        FontWeight.w500)),
                                        Text(enrichTrack!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall
                                                ?.copyWith(
                                                    color: scheme.primary)),
                                      ])
                                  : Text(text,
                                      // S7（对抗复审 F1，2026-11-10）：状态条只放
                                      // 短句。处置指引（三因+出口）在真实手机宽度
                                      // 上要 10~15 行，任何 maxLines 帽都会把它裁
                                      // 掉——全文挪进对话框，条内只留一句结论。
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium
                                          ?.copyWith(
                                              fontWeight: FontWeight.w500)),
                            ),
                            // #94：原始异常文本单行截断读不到全文——给一个
                            // 详情出口，完整错误在对话框里可选中查看。
                            if (failed && ingest.error != null)
                              TextButton(
                                onPressed: () => _showErrorDetail(context,
                                    '扫描失败：${ingest.error}'),
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                ),
                                child: const Text('详情'),
                              ),
                            if (scanning) ...[
                              // SC1：取消钮——扫描中可点；已请求后禁用显示「正在取消…」。
                              TextButton(
                                onPressed: ingest.cancelRequested
                                    ? null
                                    : () {
                                        HapticFeedback.mediumImpact();
                                        ref
                                            .read(ingestControllerProvider
                                                .notifier)
                                            .requestCancel();
                                      },
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                ),
                                child: Text(ingest.cancelRequested
                                    ? '正在取消…'
                                    : '取消'),
                              ),
                            ],
                            // S7（2026-11-10）：熔断的唯一出口。真删除超 15% 时
                            // 全量+增量两条对账路径被同一道熔断永久把守，「重试」
                            // 永远无效；这里给用户一次二次确认的机会绕过熔断。
                            if (failed &&
                                !partialEnumeration &&
                                (ingest.lastResult?.fused ?? false))
                              TextButton(
                                onPressed: () async {
                                  final ok = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      title: const Text('这些照片已经删除了吗？'),
                                      content: SingleChildScrollView(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            // 停用断言：指引全文在此完整呈现（条内
                                            // 一行装不下，见 F1）——含缺席计数与
                                            // 三因分流，用户才能判断该点哪个。
                                            Text(text),
                                            const SizedBox(height: 12),
                                            const Text('若是①你刚在系统相册删除了这些照片，'
                                                '点下方「确认已删除」完成对账——'
                                                '此操作将从本 App 移除这些照片的记录，'
                                                '照片文件早已不在系统相册，不可撤销。'),
                                            const SizedBox(height: 8),
                                            const Text('若是②存储权限被收回或③系统相册服务异常，'
                                                '请点「取消」，修复权限/等待系统恢复后重试扫描。'),
                                          ],
                                        ),
                                      ),
                                      actions: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.of(ctx).pop(false),
                                            child: const Text('取消')),
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.of(ctx).pop(true),
                                            child: const Text('确认已删除')),
                                      ],
                                    ),
                                  );
                                  if (ok != true) return;
                                  // #278：对话框等待期间本组件可能已卸载
                                  // （barrier 点掉/页面切走），不得再用 ref。
                                  if (!context.mounted) return;
                                  await ref
                                      .read(ingestControllerProvider.notifier)
                                      .startFullScan(forceAbsent: true);
                                },
                                style: TextButton.styleFrom(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                ),
                                child: const Text('确认已删除'),
                              ),
                            FilledButton.tonalIcon(
                              // 2026-11-21：与 _RescanAction 同一个忙碌定义——
                              // 后台扫描/增量/管线/对账未落位时统一禁用扫描出口。
                              // 控制器内部 _syncing/scanning 双门仍保留。
                              onPressed: scanning ||
                                      ingest.syncing ||
                                      pipelineRunning ||
                                      unreconciled
                                  ? null
                                  : () {
                                      HapticFeedback.mediumImpact();
                                      ref
                                          .read(ingestControllerProvider
                                              .notifier)
                                          .startFullScan();
                                    },
                              icon: const Icon(Icons.refresh, size: 16),
                              label: Text(partialEnumeration
                                  ? '重试扫描'
                                  : (interruptedIdle ||
                                          incompleteCancelBanner ||
                                          firstUseCancelResume
                                      ? '继续扫描'
                                      : (ingest.hasLibrary == false
                                          ? '扫描'
                                          : '重扫'))),
                              style: FilledButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 6),
                                minimumSize: const Size(0, 32),
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                    else
                      const SizedBox.shrink(),
                    if (scanning || incrementalSync)
                      LinearProgressIndicator(
                        value: (!ingest.enumerating && ingest.total > 0)
                            ? ingest.done / ingest.total
                            : null,
                        minHeight: 3,
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(2),
                          topRight: Radius.circular(2),
                        ),
                      ),
                    // P4/#78：摄入空闲或扫描收尾（done/error）但增量管线在
                    // 跑 → 显示管线进度行（scanning 态仍隐藏避免双进度）。
                    if (ingest.phase != IngestPhase.scanning)
                      Consumer(builder: (context, ref, _) {
                        final p = ref.watch(pipelineControllerProvider);
                        if (p.phase != PipelinePhase.running) {
                          return const SizedBox.shrink();
                        }
                        final zh = pipelineStageLabel(p.stage) ?? '整理';
                        final idx = pipelineStageIndex(p.stage);
                        final step =
                            idx == null ? '' : '第 ${idx + 1}/$kPipelineStageCount 步 · ';
                        final prog = ref.watch(pipelineStageProgressProvider);
                        // 断点续跑标识：默认 EnrichState(doneBase:0) 不显示，
                        // 三处既有 widget override 测试因此保持绿。
                        final resumedBase = ref.watch(enrichControllerProvider
                            .select((s) => s.doneBase > 0));
                        final resumed = p.stage == 'enrich' && resumedBase;
                        final suffix = prog == null
                            ? ''
                            : p.stage == 'enrich'
                                ? ' · 已整理 ${prog.$1}/${prog.$2} 张'
                                : ' ${prog.$1}/${prog.$2}';
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('智能整理中 · $step$zh$suffix'
                                    '${resumed ? ' · 断点续跑中' : ''}'),
                                // T6：段内计数 + 已用秒数（无计数段只显示耗时）。
                                Consumer(builder: (context, ref, _) {
                                  final sub = ref.watch(
                                      pipelineStageSubProgressProvider);
                                  return sub == null
                                      ? const SizedBox.shrink()
                                      : Text(sub.toString());
                                }),
                                if (prog != null && prog.$2 > 0)
                                  LinearProgressIndicator(
                                      value: prog.$1 / prog.$2, minHeight: 4),
                              ]),
                        );
                      }),
                  ],
                ),
              ),
            )
          : const SizedBox(width: double.infinity),
    );
  }
}

/// #94：扫描失败详情——条内只留一句结论（单行截断），完整原始错误在
/// 对话框里可选中复制。
void _showErrorDetail(BuildContext context, String detail) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('扫描失败详情'),
      content: SingleChildScrollView(
        child: SelectableText(detail,
            style: Theme.of(ctx).textTheme.bodySmall),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了')),
      ],
    ),
  );
}

/// 异常原文不上屏（logcat/详情对话框保留原文），条内按类别给中文结论。
String _categoryOf(String? raw) {
  if (raw == null || raw.isEmpty) return '未知错误';
  // 控制器已给的中文单行结论原样保留（含缺席计数）；只替换英文异常串。
  if (!RegExp(r'[A-Za-z]{3}').hasMatch(raw)) return raw;
  if (raw.contains('Permission') || raw.contains('denied')) return '相册权限不可用，请重试';
  if (raw.contains('Socket') || raw.contains('Timeout') || raw.contains('Network')) {
    return '网络连接异常，请稍后重试';
  }
  if (raw.contains('FileSystem') || raw.contains('NoSuchFile')) return '照片文件暂不可读';
  return '暂时无法完成扫描，请稍后重试';
}

/// 扫描剩余秒 → 人话（<2 分钟直接秒；分钟一位小数，消除 90s 边界
/// 「89秒→2分钟」的 33% 跳变；>10 分钟恢复整数分钟）。
String _fmtRemain(int secs) {
  if (secs < 120) return '$secs秒';
  final m = secs / 60;
  if (m >= 10) return '${m.ceil()}分钟';
  return '${m.toStringAsFixed(1).replaceAll(RegExp(r'\.0$'), '')}分钟';
}
