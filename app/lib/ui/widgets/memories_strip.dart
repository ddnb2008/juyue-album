library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/album/memories.dart';
import '../../features/album/memories_display_state.dart';
import '../motion.dart';
import '../pages/photo_grid_page.dart';
import '../tokens.dart';
import '../widgets/photo_image.dart';

/// 今日回忆条（批B T2 三态重设计）：接 [memoriesSessionExpandedProvider] 与
/// 日期门 [shouldExpandMemories]（memories_display_state，勿在此重实现）。
///
/// 三态：
/// - 隐藏：无组 / provider 加载或出错 / 日期未读盘 → 零高度，不写日期键；
/// - 展开 212dp：本 state 生命周期内日期门放行（每本地日首次打开相册）；
/// - 胶囊 40dp：当日已展示或用户收起后；点按重展开不消耗当日一次。
///
/// 门控只在读盘完成时判一次：进程存活期跨零点不重判「今日」，下次冷启
/// 再重评（批B 裁决 §8(iv)；用户报「过零点没换天」再议，观察项）。
/// 读盘异常/异常缓慢 → fail-open 展开一次（写当日键），读盘到货后重判。
class MemoriesStrip extends ConsumerStatefulWidget {
  const MemoriesStrip({super.key});

  @override
  ConsumerState<MemoriesStrip> createState() => _MemoriesStripState();
}

class _MemoriesStripState extends ConsumerState<MemoriesStrip> {
  /// 日期读盘是否完成（未完成前先隐藏，防闪烁/防空胶囊）。
  bool _readDone = false;
  String? _lastShown;

  /// 读盘未在首个数据帧归来的 fail-open（视同读失败，展开一次）。
  bool _failOpenFired = false;
  bool _failOpenArmed = false;

  /// 日期门判定结果（只决一次；fail-open 后读盘到货会作废重判一次）。
  bool? _expandDecision;

  /// 当日日期键已写过（展开决策时恰一次；胶囊重开/重建不写）。
  bool _wroteDate = false;

  /// 惰性建：viewportFraction 依赖首帧 MediaQuery 宽（转屏不重算，可接受）。
  PageController? _pageController;

  @override
  void initState() {
    super.initState();
    _readGate();
  }

  Future<void> _readGate() async {
    final lastShown = await MemoriesDateStore().lastExpandedDate();
    if (!mounted) return;
    setState(() {
      _lastShown = lastShown;
      _readDone = true;
      // fail-open 早决（读盘未归时展开）在真实值到货后重判一次；
      // _wroteDate 守卫保证不重复写键。用户已显式表态则不翻案。
      if (_failOpenFired &&
          ref.read(memoriesSessionExpandedProvider) == null) {
        _expandDecision = null;
      }
    });
  }

  /// 读盘未归的兜底：下一帧仍未归即 fail-open（测试环境无插件时读盘
  /// 永不归来，靠这里展开；生产读盘毫秒级、数据帧更晚，几乎不触发）。
  void _armFailOpen() {
    if (_failOpenArmed) return;
    _failOpenArmed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _readDone || _expandDecision != null) return;
      setState(() => _failOpenFired = true);
      debugPrint('[memories] 日期读盘未在首数据帧完成，fail-open 展开');
    });
  }

  @override
  void dispose() {
    _pageController?.dispose();
    super.dispose();
  }

  /// 展开判定（三问②的边界全收在此）：会话态显式 false=用户收起 → 胶囊；
  /// 显式 true=胶囊重开 → 展开（不写键，不消耗当日一次）；null → 日期门，
  /// 放行时写当日键恰一次。读盘未归返 null（本帧隐藏）。
  bool? _resolve(List<MemoryGroup> groups, bool? session) {
    if (session != null) return session;
    if (_expandDecision != null) return _expandDecision;
    if (_readDone || _failOpenFired) {
      final expand = _readDone
          ? shouldExpandMemories(
              now: DateTime.now(),
              lastShown: _lastShown,
              groupCount: groups.length,
            )
          : true;
      _expandDecision = expand;
      if (expand && !_wroteDate) {
        _wroteDate = true;
        MemoriesDateStore().markExpandedToday(DateTime.now());
      }
      return _expandDecision;
    }
    _armFailOpen();
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final memAsync = ref.watch(memoriesProvider);
    final session = ref.watch(memoriesSessionExpandedProvider);
    return memAsync.maybeWhen(
      skipLoadingOnReload: true,
      data: (groups) {
        // 隐藏态：无组不写日期键；读盘未归先隐藏（计划 loading 口径）。
        if (groups.isEmpty) return const SizedBox.shrink();
        final decision = _resolve(groups, session);
        if (decision == null) return const SizedBox.shrink();
        return AnimatedSize(
          duration: kMotionStandard,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child:
              decision ? _buildExpanded(context, groups) : _buildPill(context, groups),
        );
      },
      orElse: () => const SizedBox.shrink(),
    );
  }

  /// 展开态 212dp：8(顶距)+32(标题行)+4+168(卡区)。
  Widget _buildExpanded(BuildContext context, List<MemoryGroup> groups) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 32,
            child: Row(
              children: [
                Text('今日回忆',
                    style: Theme.of(context).textTheme.titleSmall),
                const Spacer(),
                IconButton(
                  onPressed: () => ref
                      .read(memoriesSessionExpandedProvider.notifier)
                      .state = false,
                  icon: const Icon(Icons.close),
                  iconSize: 18,
                  tooltip: '收起',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 32, height: 32),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(height: 168, child: _buildPageView(context, groups)),
        ],
      ),
    );
  }

  Widget _buildPageView(BuildContext context, List<MemoryGroup> groups) {
    final w = MediaQuery.sizeOf(context).width;
    // 页宽 120（卡 112 + 右距 8）；fraction 以条内宽（w-24）为基准。
    final fraction = w > 24 ? (120 / (w - 24)).clamp(0.0, 1.0) : 1.0;
    final controller =
        _pageController ??= PageController(viewportFraction: fraction);
    return PageView.builder(
      controller: controller,
      padEnds: false,
      itemCount: groups.length,
      itemBuilder: (_, i) {
        final g = groups[i];
        // 单组不留右距（无空白尾页）；多组每页右距 8 形成页间距。
        return Padding(
          padding: EdgeInsets.only(right: groups.length == 1 ? 0 : 8),
          child: _MemoryCard(group: g),
        );
      },
    );
  }

  /// 胶囊态 40dp：单行入口，tap 重展开（会话态 true，不写日期键）。
  Widget _buildPill(BuildContext context, List<MemoryGroup> groups) {
    final textTheme = Theme.of(context).textTheme;
    return SizedBox(
      height: 40,
      child: Tooltip(
        message: '展开今日回忆',
        child: InkWell(
          onTap: () => ref
              .read(memoriesSessionExpandedProvider.notifier)
              .state = true,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Text('今日回忆 · ${groups.length} 组',
                    style: Theme.of(context).textTheme.bodyMedium),
                const Spacer(),
                // C 案：胶囊与大卡同口径披露，回退组存在时补一句说明。
                if (groups.any((g) => g.usedNearbyFallback))
                  Flexible(
                    child: Text(kMemoriesFallbackLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall),
                  ),
                const Icon(Icons.expand_more),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 112×168 满铺封面大卡：渐变 scrim + 白字两行（回退时加披露行），整卡 tap 进 albumGrid。
class _MemoryCard extends StatelessWidget {
  const _MemoryCard({required this.group});

  final MemoryGroup group;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cover = group.photos.first;
    // C 案：当日无照片回退 ±3 天时，大卡与胶囊都诚实披露同一句话。
    final fallbackLine =
        group.usedNearbyFallback ? kMemoriesFallbackLine : null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.l),
      child: SizedBox(
        width: 112,
        height: 168,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => context.pushNamed('albumGrid', extra: PhotoGridArgs(
              // 回退组点进网格不能沿用「N 年前的今天」——同一披露句随标题带入。
              title: group.usedNearbyFallback
                  ? '${group.yearsAgo} 年前的今天（$kMemoriesFallbackLine）'
                  : '${group.yearsAgo} 年前的今天',
              photoIds: group.photos.map((m) => m.id).toList(),
              mode: PhotoGridMode.browse,
            )),
            child: Stack(fit: StackFit.expand, children: [
              PhotoImage(
                path: cover.thumbPath ?? cover.path,
                cacheWidth: 336,
                fit: BoxFit.cover,
                borderRadius: AppRadius.l,
              ),
              const Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment(0, 0.15),
                      end: Alignment.bottomCenter,
                      colors: [Color(0x00000000), Color(0xB3000000)],
                      stops: [0.42, 1.0],
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${group.yearsAgo} 年前的今天',
                          style: textTheme.titleSmall
                              ?.copyWith(color: Colors.white)),
                      const SizedBox(height: 2),
                      Text('${group.photos.length} 张',
                          style: textTheme.bodySmall
                              ?.copyWith(color: Colors.white.withAlpha(217))),
                      if (fallbackLine != null) ...[
                        const SizedBox(height: 1),
                        Text(fallbackLine,
                            style: textTheme.labelSmall
                                ?.copyWith(color: Colors.white.withAlpha(217))),
                      ],
                    ],
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
