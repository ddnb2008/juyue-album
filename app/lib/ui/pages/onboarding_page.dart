import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../data/model_store/local_mode_gate.dart';
import '../../data/model_store/model_manifest.dart';
import '../../features/local_mode/active_mode.dart';
import '../../features/local_mode/onboarding_store.dart';
import '../../features/settings/model_manage_page.dart' show formatModelBytes;

/// 首启引导页（两卡选择：云端智能档 / 本地离线档）。
///
/// 首次打开 App 时显示，用户选择后写入 SharedPreferences 并导航到相册页。
/// 之后不再出现（router redirect 层检查）。
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({
    super.key,
    this.missingNames = _productionMissingNames,
    this.setActiveMode = ActiveModePrefs.setActiveMode,
    this.store = const OnboardingStore(),
  });

  /// 组 A 缺失件名（生产走 [missingLocalModeAssets]，测试注入）。
  final Future<List<String>> Function() missingNames;

  /// 档位落盘（生产走 [ActiveModePrefs.setActiveMode]，测试注入）。
  final Future<void> Function(ActiveMode) setActiveMode;

  /// 首启状态持久化（可实例化的轻量 store，测试可替换）。
  final OnboardingStore store;

  static Future<List<String>> _productionMissingNames() =>
      missingLocalModeAssets();

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  String _selection = 'cloud';
  bool _committing = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('掬月'),
            Text(
              '让 AI 替你收藏人间',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
        automaticallyImplyLeading: false,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
          child: RadioGroup<String>(
            groupValue: _selection,
            onChanged: (value) {
              if (value != null) setState(() => _selection = value);
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '选择整理模式',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  '两种模式均可随时在设置中切换',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
                const SizedBox(height: 32),
                _buildCloudCard(context),
                const SizedBox(height: 16),
                _buildLocalCard(context),
                const SizedBox(height: 32),
                _buildButtonRow(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCloudCard(BuildContext context) {
    return Card(
      child: InkWell(
        onTap: () => setState(() => _selection = 'cloud'),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(
                Icons.cloud_upload,
                size: 48,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '云端智能档（推荐）',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '上传压缩后的中等尺寸照片到云端进行智能分析\n'
                      '• 需要网络连接\n'
                      '• 整理时间取决于照片数量\n'
                      '• 照片仅用于分析，不做其他用途',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ],
                ),
              ),
              const Radio<String>(value: 'cloud'),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLocalCard(BuildContext context) {
    final size = formatModelBytes(totalBytesFor(ModelGroup.egg2));
    return Card(
      child: InkWell(
        onTap: () => setState(() => _selection = 'local'),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(
                Icons.phone_android,
                size: 48,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '本地离线档',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '下载约 $size 模型到本地离线运行\n'
                      '• 下载后无需网络连接\n'
                      '• 整理时间取决于照片数量\n'
                      '• 模型仅在本设备运行',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ],
                ),
              ),
              const Radio<String>(value: 'local'),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildButtonRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        TextButton(
          onPressed: _skipOnboarding,
          // #59（2026-11-13）：跳过=暂用云端档并落库，此后不再回到本页。
          // 旧文案「稍后设置」让用户以为「现在不决定」，实际却静默把云端档
          // 写成既成事实——文案必须如实披露跳过的真实后果。
          child: const Text('稍后设置，先用云端档'),
        ),
        const SizedBox(width: 16),
        FilledButton(
          onPressed: _confirmSelection,
          child: const Text('开始使用'),
        ),
      ],
    );
  }

  Future<void> _skipOnboarding() async {
    if (_committing) return;
    await _commitChoice('skip', ActiveMode.cloud);
  }

  Future<void> _confirmSelection() async {
    if (_committing) return;
    final choice = _selection;
    if (choice == 'cloud') {
      await _commitChoice(choice, ActiveMode.cloud);
      return;
    }

    try {
      final missing = await widget.missingNames();
      if (missing.isEmpty) {
        await _commitChoice(choice, ActiveMode.local);
        return;
      }

      if (!mounted) return;
      // 对话框确认后仍在本页 → 用 await 前缓存的 router 导航，避免跨 await 直接用 BuildContext。
      final router = GoRouter.of(context);
      final size = formatModelBytes(totalBytesFor(ModelGroup.egg2));
      final shouldDownload = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('需要下载模型'),
          content: Text(
            '本地离线档需要先下载模型（约 $size），是否前往下载？\n'
            // #16 披露：下载分支只落完成标记不切档，档位此刻仍是云端。
            '模型下载完成前暂用云端档，完成后可在设置里切换到本地模式。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('前往下载'),
            ),
          ],
        ),
      );
      if (shouldDownload == true) {
        // #16（2026-11-13）：先落完成标记再跳下载页。生产 redirect 对
        // 「引导未完成」的任何目标都会重写回 /onboarding，本分支原先不写
        // 键，「前往下载」在真机上永远被弹回引导页=死路由。写 'local'
        // 记录用户所选档位；本地档位的实际生效等模型下载完成后在设置里
        // 切换（setActiveMode(local) 缺件会抛，下载前不可调，见 #33 顺序）。
        await widget.store.set('local');
        router.go('/settings/models');
      }
    } catch (e) {
      // #33：缺件清单/存储读取抛错不裸奔出 onPressed——就地中文提示，
      // 留在本页可重试或改选云端档，任何键都不落。
      debugPrint('[onboarding] 本地档检查失败: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('设置未完成，请重试')));
    }
  }

  /// #33（2026-11-13）：先落档位、后落引导完成标记。
  ///
  /// 顺序即隐私安全：档位写入失败（缺件 StateError / 存储 IO 异常）时
  /// 完成标记尚未落库，引导页保留、用户可重试或改选云端档——不会出现
  /// 「引导已完成、档位回落云端默认」的静默反转（旧顺序 store.set 在前，
  /// 本地选择会被吞成云端上传且再无入口可见）。任何失败都不导航。
  /// #271（2026-11-13）：_committing 守卫防止并发 tap 提交矛盾选择。
  Future<void> _commitChoice(String choice, ActiveMode mode) async {
    if (_committing) return;
    _committing = true;
    try {
      try {
        await widget.setActiveMode(mode);
      } catch (e) {
        // 云端档=全 App 默认档（active_mode 键缺省即云端，displayCurrent/
        // current 同源判默认）：该写入失败无功能后果，不阻塞引导完成
        // （2026-11-14 真机手测：release 首装 SP 写入抛错曾把云端/稍后
        // 设置两键全堵死在引导页）。本地档仍按 #33 阻塞：写不进=不落
        // 完成标记，防止「选了本地上传却静默回落云端」的反转。
        if (mode != ActiveMode.cloud) rethrow;
        debugPrint('[onboarding] 云端档位写入失败，按默认云端档放行: $e');
      }
      // 完成标记：store.set 内部吞错（写失败本次放行，下次冷启再试）。
      await widget.store.set(choice);
    } catch (e) {
      debugPrint('[onboarding] 首启设置失败: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('设置未完成，请重试')));
      return;
    } finally {
      _committing = false;
    }
    if (!mounted) return;
    context.go('/');
  }
}
