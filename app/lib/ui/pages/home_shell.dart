import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../motion.dart';
import 'album_page.dart' show clearAlbumSelection;
import '../../features/agent/assistant_controller.dart'
    show assistantControllerProvider;
import '../../features/scan/ingest_controller.dart';
import '../../features/pipeline/pipeline_controller.dart';

/// 应用主壳：底部导航（相册 / 分类 + 居中凸起助手 dock 大圆钮）。
/// 设置已迁相册页顶栏齿轮入口。
/// 2026-11-14：用户拍板「助手居中+加大」——NavigationBar 换自绘底栏
/// （同高 80+安全区），中央 68dp 圆形 dock（边框+阴影），一点直达助手页；
/// 两侧相册/分类 destination 块选中态仍 primary 色，goBranch 分支序号不变
/// （相册=0 / 分类=1 / 助手=2，dock 只是视觉居中不改分支序）。
/// 2026-11-21 T3：二次返回退出+忙碌收后台——shell 根 PopScope 拦截。
class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key, required this.navigationShell, this.nowClock});

  final StatefulNavigationShell navigationShell;
  
  /// 可注入时钟（widget 测试无法推进真实时钟）。
  final DateTime Function()? nowClock;

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell> {
  DateTime? _lastBackPress;
  static const Duration _exitWindow = Duration(seconds: 2);
  
  static const MethodChannel _taskChannel = MethodChannel('app/task');

  void _go(WidgetRef ref, int index) {
    // T6：切离相册底栏 tab 时清掉全局多选态，返回后点图直接进详情。
    if (widget.navigationShell.currentIndex == 0 && index != 0) {
      clearAlbumSelection(ref);
    }
    widget.navigationShell.goBranch(
      index,
      initialLocation: index == widget.navigationShell.currentIndex,
    );
  }

  /// 忙碌态判定：与 54c4efa 完全一致（album_page.dart:439-442 + ingest_status_bar.dart:338-341）。
  /// 后台扫描/增量/管线跑/对账未落位 = 忙碌。
  bool _isLibraryBusy() {
    final ingest = ref.watch(ingestControllerProvider);
    final pipeline = ref.watch(pipelineControllerProvider);
    return ingest.phase == IngestPhase.scanning ||
        ingest.syncing ||
        pipeline.phase == PipelinePhase.running ||
        !ingest.reconciled;
  }

  /// 收后台：调原生 moveTaskToBack，PlatformException 时降级为显示提示（不退出）。
  Future<void> _moveTaskToBack() async {
    try {
      await _taskChannel.invokeMethod('moveTaskToBack');
    } on PlatformException {
      // 通道失败=降级为不忙碌路径：显示退出提示。
      _showExitPrompt();
    }
  }

  void _showExitPrompt() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('再按一次退出'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _exitApp() async {
    await SystemNavigator.pop();
  }

  /// 返回键处理：忙碌=收后台；非忙碌=2s 窗口双返退出。
  Future<bool> _onPopInvokedWithResult<T>(bool didPop, T? result) async {
    if (didPop) return true;

    // A2-3：助手忙时首次返回即停止本轮（不退出、不收后台、不弹双返提示）。
    if (ref.read(assistantControllerProvider).busy) {
      ref.read(assistantControllerProvider.notifier).cancelRound();
      return false;
    }
    final busy = _isLibraryBusy();
    if (busy) {
      // 忙碌：收后台不杀进程。
      await _moveTaskToBack();
      return false;
    }
    
    // 非忙碌：双返退出逻辑。
    final now = (widget.nowClock ?? DateTime.now)();
    if (_lastBackPress == null || now.difference(_lastBackPress!) > _exitWindow) {
      // 首次或窗口过期：显示提示。
      _showExitPrompt();
      _lastBackPress = now;
      return false;
    }
    
    // 2s 内二次按压：退出。
    await _exitApp();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: _onPopInvokedWithResult,
      child: Scaffold(
        body: TabFade(
          index: widget.navigationShell.currentIndex,
          child: widget.navigationShell,
        ),
        // K4：键盘弹出期间（viewInsets.bottom > 0）不渲染底栏——Scaffold 会把它
        // 压成窄带、中央圆钮被裁；键盘收起后原样恢复。PopScope 逻辑不动。
        bottomNavigationBar: MediaQuery.viewInsetsOf(context).bottom > 0
            ? null
            : SafeArea(
                child: SizedBox(
                  height: 80,
                  child: Material(
                    key: const Key('home_bottom_bar'),
                    color: scheme.surfaceContainer,
                    child: Row(
                      children: [
                        _buildDestination(context, ref, 0,
                            Icons.photo_library_outlined, Icons.photo_library, '相册'),
                        Expanded(
                          child: Center(child: _buildAssistantDock(context, ref)),
                        ),
                        _buildDestination(context, ref, 1,
                            Icons.category_outlined, Icons.category, '分类'),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  /// 两侧常规 destination 块：图标+标签，选中态 primary 色。
  Widget _buildDestination(
      BuildContext context, WidgetRef ref, int index, IconData outlined,
      IconData filled, String label) {
    final scheme = Theme.of(context).colorScheme;
    final selected = widget.navigationShell.currentIndex == index;
    final color = selected ? scheme.primary : scheme.onSurfaceVariant;
    return Expanded(
      child: InkWell(
        onTap: () => _go(ref, index),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(selected ? filled : outlined,
                color: color, fill: selected ? 1 : 0),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(fontSize: 12, color: color)),
          ],
        ),
      ),
    );
  }

  /// 中央助手 dock：68dp 圆钮，边框+阴影凸起，视觉重心指向助手。
  Widget _buildAssistantDock(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final selected = widget.navigationShell.currentIndex == 2;
    final color = selected ? scheme.primary : scheme.onSurfaceVariant;
    return Semantics(
      button: true,
      label: '助手',
      child: InkWell(
        key: const Key('assistant_dock'),
        onTap: () => _go(ref, 2),
        customBorder: const CircleBorder(),
        child: Ink(
          width: 68,
          height: 68,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: selected
                ? scheme.primaryContainer
                : scheme.surfaceContainerHighest,
            border: Border.all(
                color: selected ? scheme.primary : scheme.outlineVariant),
            boxShadow: [
              BoxShadow(
                color: scheme.shadow.withValues(alpha: 0.25),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(selected ? Icons.smart_toy : Icons.smart_toy_outlined,
                  color: color, fill: selected ? 1 : 0),
              Text('助手',
                  style: textTheme.labelSmall?.copyWith(color: color)),
            ],
          ),
        ),
      ),
    );
  }
}
