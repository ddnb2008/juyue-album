/// 云端/本地档切换 tile：组 A 8 件齐备才亮「切换到本地模式」。
///
/// 两处复用（设置页 + 模型管理页）；切本地双确认披露云功能停用与人脸模型需手动放置，
/// 回云一次确认。UI 文案全中文。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:juyue_album/data/model_store/local_mode_gate.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart'
    show assistantControllerProvider;
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart' show appDatabaseProvider;
import 'package:juyue_album/features/search/search_controller.dart' show albumSearchControllerProvider;

/// 可注入的档位切换面（widget 测试不碰真实 path_provider/偏好）。
class ModeSwitchController {
  const ModeSwitchController({
    required this.current,
    required this.missingNames,
    required this.setActiveMode,
  });

  /// 读取当前档。
  final Future<ActiveMode> Function() current;

  /// 组 A 缺失件名（manifest 驱动的 8 件磁盘态）。
  final Future<List<String>> Function() missingNames;

  /// 落盘档位。
  final Future<void> Function(ActiveMode) setActiveMode;

  /// 生产接线（设置页/管理页共用）。
  static final ModeSwitchController production = ModeSwitchController(
    current: ActiveModePrefs.current,
    missingNames: () => missingLocalModeAssets(),
    setActiveMode: ActiveModePrefs.setActiveMode,
  );
}

/// 档位切换区（当前档、切档按钮、缺件原因）。
///
/// [missingNamesOverride] 由模型管理页按 store 磁盘态逐帧传入（下载完成即点亮）；
/// 设置页留空，走 controller 的异步磁盘态查询。
class ModeSwitchTile extends StatefulWidget {
  const ModeSwitchTile({
    super.key,
    this.controller,
    this.missingNamesOverride,
    this.refreshToken = 0,
  });

  /// 测试注入；生产恒 [ModeSwitchController.production]。
  final ModeSwitchController? controller;

  /// 页面已算好的缺件名（优先于 controller 的异步查询）。
  final List<String>? missingNamesOverride;

  /// 从模型管理页返回时递增，强制重读档位与磁盘态。
  final int refreshToken;

  @override
  State<ModeSwitchTile> createState() => _ModeSwitchTileState();
}

class _ModeSwitchTileState extends State<ModeSwitchTile> {
  ActiveMode? _mode;
  List<String> _missing = const [];
  String? _error;
  String? _successMessage;

  ModeSwitchController get _controller =>
      widget.controller ?? ModeSwitchController.production;

  @override
  void didUpdateWidget(covariant ModeSwitchTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshToken != widget.refreshToken) unawaited(_refresh());
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final controller = _controller;
    try {
      final mode = await controller.current();
      final missing = widget.missingNamesOverride ??
          (mode == ActiveMode.cloud
              ? await controller.missingNames()
              : const <String>[]);
      if (!mounted) return;
      setState(() {
        _mode = mode;
        _missing = missing;
        _error = null;
        _successMessage = null;
      });
    } catch (e) {
      // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
      debugPrint('[model-mode] 读取状态失败: $e');
      if (!mounted) return;
      setState(() => _error = '无法读取本地模型状态，请重试');
    }
  }

  Future<void> _switchTo(ActiveMode target) async {
    // 生产树有 ProviderScope；独立注入控制器的 widget 测试可不挂容器。
    final container = context.getInheritedWidgetOfExactType<UncontrolledProviderScope>()?.container;
    final assistantBusy = target == ActiveMode.local &&
        container?.read(assistantControllerProvider).busy == true;
    final ok = target == ActiveMode.local
        ? await _confirmTwice(
            busyNote: assistantBusy
                ? '助手正在回答；切换后会立即停止本轮，已生成的提案不会执行。'
                : null)
        : await _confirmCloud();
    if (ok != true || !mounted) return;
    final controller = _controller;
    try {
      // A2-3：确认后先停本轮，再切模式（忙时否则后台继续上传）。
      if (assistantBusy) {
        container?.read(assistantControllerProvider.notifier).cancelRound();
      }
      await controller.setActiveMode(target);
      container?.invalidate(appDatabaseProvider);
      container?.invalidate(albumSearchControllerProvider);
      await _refresh();
      if (!mounted) return;
      final label = target == ActiveMode.local ? '本地模式' : '云端模式';
      setState(() => _successMessage = '已切换为$label，重启 App 后生效全部处理能力；照片库已切换到对应模式。');
    } catch (e) {
      // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
      debugPrint('[model-mode] 切换失败: $e');
      if (!mounted) return;
      setState(() {
        _error = '模式切换失败，请重试';
        _successMessage = null;
      });
    }
  }

  Future<bool?> _confirmTwice({String? busyNote}) async {
    final first = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('切换到本地模式？'),
        content: const Text('切换后照片仅在本地处理，云端功能将停用。'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('继续')),
        ],
      ),
    );
    if (first != true || !mounted) return null;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('请再次确认'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                '云端 OCR、视觉向量与助手等云端功能将停用；本地模式下人脸识别需自行放好两份 fp16 模型文件（应用支持目录 models/egg2/face/），缺任一份则跳过人脸步骤。'
                '两套数据相互独立，随时可切回云端模式。'
                '云端档助手会把提问、历史、检索词、检索到的文字与库内名称发给模型。'),
            if (busyNote != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(busyNote),
              ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认切换')),
        ],
      ),
    );
  }

  Future<bool?> _confirmCloud() => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('切回云端模式？'),
          content: const Text('云端功能将恢复，已下载的本地模型会保留；两套数据相互独立。'),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认切换')),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mode = _mode;
    final toLocal = mode == ActiveMode.cloud;
    final missing = widget.missingNamesOverride ?? _missing;
    final canSwitchToLocal = missing.isEmpty;
    final buttonLabel = toLocal ? '切换到本地模式' : '切回云端模式';
    return Card(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('当前模式：${switch (mode) {
                  ActiveMode.cloud => '云端模式',
                  ActiveMode.local => '本地模式',
                  null => '读取中',
                }}',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            if (_error != null)
              Text(_error!, style: TextStyle(color: scheme.error))
            else if (_successMessage != null)
              Text(_successMessage!, style: TextStyle(color: scheme.primary))
            else if (toLocal && !canSwitchToLocal) ...[
              const Text('本地模式核心模型尚未下载齐全，暂不可切换。'),
              const SizedBox(height: 4),
              Text('缺少：${missing.join('、')}',
                  style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: mode == null || (toLocal && !canSwitchToLocal)
                  ? null
                  : () => _switchTo(toLocal ? ActiveMode.local : ActiveMode.cloud),
              child: Text(buttonLabel),
            ),
          ],
        ),
      ),
    );
  }
}
