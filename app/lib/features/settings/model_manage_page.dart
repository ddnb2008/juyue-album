/// 本地模型管理页（设置「本地模型」区进入）。
///
/// 顶部先亮「还需下载约 X」；两组文件清单 + 合计 + 状态 chip；「下载」先出确认
/// 弹窗，再走 store 层单例下载流（退出页面不中断、重进回显）。文案全中文，
/// 术语恒「已就绪」。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/features/settings/model_mode_switch.dart';
import 'package:juyue_album/ui/tokens.dart';

/// 人类可读字节数（组合计与逐文件尺寸同一口径）；十进制千进（1 MB = 1000 KB），
/// 与系统流量统计同一口径。
String formatModelBytes(int bytes) {
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000 * 1000) return '${(bytes / 1000).toStringAsFixed(1)} KB';
  return '${(bytes / (1000 * 1000)).toStringAsFixed(1)} MB';
}

/// 组内尚未就绪件的字节合计（清单减去盘上已就绪件）。
int pendingDownloadBytes(ModelGroup group, bool Function(ModelAsset) isReady) =>
    assetsFor(group)
        .where((a) => !isReady(a))
        .fold(0, (sum, a) => sum + a.sizeBytes);

/// 页顶「还需下载」行；两组全就绪返回 null（不显示）。
String? pendingDownloadLine(int coreBytes, int ocrBytes) {
  if (coreBytes + ocrBytes <= 0) return null;
  return '还需下载约 ${formatModelBytes(coreBytes + ocrBytes)}'
      '（${[
        if (coreBytes > 0) '核心 ${formatModelBytes(coreBytes)}',
        if (ocrBytes > 0) 'OCR ${formatModelBytes(ocrBytes)}',
      ].join(' + ')}），建议在 Wi-Fi 下进行';
}

/// 组标题 + 落盘目录。
String groupTitle(ModelGroup group) => switch (group) {
      ModelGroup.egg2 => '本地模式核心模型',
      ModelGroup.paddle => '本地 OCR 模型',
    };

/// 单件状态文案：磁盘已就绪 > 下载中 x% > 失败 > 未下载。
String statusLabel(ModelDownloadStore store, ModelAsset asset, ModelDownloadState state) {
  if (store.isReady(asset)) return '已就绪';
  if (state.group == asset.group &&
      state.activeFileName == asset.fileName &&
      !state.finished) {
    return '下载中${(state.fraction * 100).toStringAsFixed(0)}%';
  }
  if (state.group == asset.group &&
      state.failedFileName == asset.fileName) {
    return '失败';
  }
  return '未下载';
}

/// 模型管理页。[store]/[modeController] 可注入（widget 测试注入临时目录，不碰真网/真偏好）。
class ModelManagePage extends StatefulWidget {
  const ModelManagePage({super.key, this.store, this.modeController});

  final ModelDownloadStore? store;
  final ModeSwitchController? modeController;

  @override
  State<ModelManagePage> createState() => _ModelManagePageState();
}

class _ModelManagePageState extends State<ModelManagePage> {
  ModelDownloadStore? _store;
  String? _loadError;
  ModelDownloadState _state = const ModelDownloadState();

  @override
  void initState() {
    super.initState();
    final injected = widget.store;
    if (injected != null) {
      _store = injected;
      _state = injected.current;
      return;
    }
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final store = await ModelDownloadStore.instance();
      if (!mounted) return;
      setState(() {
        _store = store;
        _state = store.current;
      });
    } catch (e) {
      // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
      debugPrint('[model-manage] 读取目录失败: $e');
      if (!mounted) return;
      setState(() => _loadError = '无法读取应用文件目录，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('本地模型')),
      body: StreamBuilder<ModelDownloadState>(
        initialData: _state,
        stream: _store?.states,
        builder: (context, snapshot) {
          final state = snapshot.data ?? _state;
          final store = _store;
          // 下载前先知道代价：清单减去盘上已就绪件，随下载落盘逐件递减。
          final line = store == null
              ? null
              : pendingDownloadLine(
                  pendingDownloadBytes(ModelGroup.egg2, store.isReady),
                  pendingDownloadBytes(ModelGroup.paddle, store.isReady),
                );
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
            children: [
              if (_loadError != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(_loadError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                )
              else if (store == null)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: Center(child: CircularProgressIndicator()),
                )
              else ...[
                if (line != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Text(line, style: Theme.of(context).textTheme.bodySmall),
                  ),
                for (final group in ModelGroup.values) ...[
                  _GroupCard(store: store, group: group, state: state),
                  const SizedBox(height: 12),
                ],
                ModeSwitchTile(
                  controller: widget.modeController,
                  missingNamesOverride: store.missingEgg2Names(),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.store, required this.group, required this.state});

  final ModelDownloadStore store;
  final ModelGroup group;
  final ModelDownloadState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final assets = assetsFor(group);
    final readyCount = assets.where(store.isReady).length;
    final downloading = state.group == group && state.isDownloading;
    final busyElsewhere = state.isDownloading && !downloading;
    final failed = state.group == group && state.failedFileName != null;
    final unavailable = store.unavailableReason(group);
    // 逐组活跃版本：仅描述本组下载目标，v1 兼容根路径，运行时消费面本批恒 v1。
    final activeVersion = store.assetStore.versionFor(group);

    return Card(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.l),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.15), width: 0.5),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(groupTitle(group), style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              '${assets.length} 个文件 · 合计 ${formatModelBytes(totalBytesFor(group))} · 已就绪 $readyCount/${assets.length}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            // 单行承载下载位置与版本说明：布局高度与 T5 前逐字一致，
            // 避免多一行把屏内「取消下载」按钮挤出可点区域。
            // 版本仅描述下载目标；消费面本批恒 v1，运行时仍从旧路径读取。
            Text(
              '下载位置：${versionDirFor(group, activeVersion)}/'
              '${activeVersion <= 1
                  ? '（下载目标版本 v1 · 暂无上一版本）'
                  : '（下载目标版本 v$activeVersion · 本版保留上一版可回滚）'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            for (final asset in assets)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: InkWell(
                  // MD-df6：已就绪件长按重下（自救尺寸匹配的损坏件）；
                  // 下载中禁用（含另一组在下载），未就绪件无副本可删。
                  onLongPress: store.isReady(asset) && !state.isDownloading
                      ? () => _confirmForce(context, asset)
                      : null,
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${asset.fileName} · ${formatModelBytes(asset.sizeBytes)}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Chip(
                        label: Text(statusLabel(store, asset, state)),
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                ),
              ),
            if (downloading && state.activeFileName != null) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: state.fraction.clamp(0.0, 1.0)),
              const SizedBox(height: 4),
              Text('正在下载 ${state.activeFileName} · ${(state.fraction * 100).toStringAsFixed(0)}%',
                  style: Theme.of(context).textTheme.bodySmall),
            ],
            if (failed) ...[
              const SizedBox(height: 8),
              Text('下载失败：${state.failedFileName}（${state.failedMessage ?? '网络异常'}）',
                  style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 8),
            if (unavailable != null)
              Text(unavailable, style: Theme.of(context).textTheme.bodySmall),
            if (busyElsewhere)
              const Text('另一组正在下载，请等待完成或取消。',
                  style: TextStyle(fontSize: 12)),
            Row(
              children: [
                FilledButton.tonal(
                  onPressed: (downloading || busyElsewhere || unavailable != null)
                      ? null
                      : () => _confirm(context),
                  child: Text(failed ? '重试下载' : '下载'),
                ),
                if (downloading) ...[
                  const SizedBox(width: 12),
                  TextButton(onPressed: store.cancel, child: const Text('取消下载')),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirm(BuildContext context) async {
    final assets = assetsFor(group);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('下载${groupTitle(group)}'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('建议连接 Wi-Fi 后下载，避免消耗大量移动流量。'),
              const SizedBox(height: 12),
              for (final a in assets) Text('${a.fileName} · ${formatModelBytes(a.sizeBytes)}'),
              const SizedBox(height: 12),
              Text('合计 ${formatModelBytes(totalBytesFor(group))}'),
              const Text('已就绪的文件会自动跳过，下载中可随时取消。'),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('开始下载')),
        ],
      ),
    );
    // tryStart 不足时写 state.failedMessage，沿用既有「下载失败」行显示中文原因；
    // 按钮不预禁用，点击永远能拿到真实原因。
    if (ok == true) store.tryStart(group);
  }

  /// MD-df6：已就绪件长按重下确认框——明示删除本地副本；失败沿用既有失败态。
  Future<void> _confirmForce(BuildContext context, ModelAsset asset) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重新下载'),
        content: Text(
            '将删除「${asset.fileName}」的本地副本并重新下载'
            '（约 ${formatModelBytes(asset.sizeBytes)}），下载完成前该文件不可用。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除并重新下载')),
        ],
      ),
    );
    if (ok == true) unawaited(store.forceRedownload(asset));
  }
}
