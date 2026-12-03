/// 助手 tab（M6 spec §3.5）：会话流 = 用户气泡/助手气泡/状态 pill/
/// 图片行/确认卡；空态三行能力示例；输入栏常底。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/db/agent_session_dao.dart' show AgentSessionRow;
import '../../core/db/app_database.dart';
import '../../data/llm/agent_client.dart';
import '../../features/agent/agent_tools.dart';
import '../../features/agent/assistant_controller.dart';
import '../../features/agent/library_greeting.dart'
    show greetingIsEmptyLibrary, libraryGreetingProvider;
import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../../features/local_mode/active_mode.dart'
    show ActiveMode, ActiveModePrefs;
import '../motion.dart';
import '../tokens.dart';
import '../widgets/photo_image.dart';
import '../widgets/photo_detail_context.dart';
import '../widgets/images_row_widget.dart';
import '../widgets/section_header.dart' show numeralSpans;
import 'photo_grid_page.dart';

/// 测试辅助：用空库 + 离线 channel 把 controller 供体替换为不触网版本。
/// 同时 override appDatabaseProvider（_EmptyHint 的 libraryGreetingProvider 依赖它）。
List<Override> assistantDbOverridesForTest(AppDatabase db,
    {ToolDeps Function()? depsFactory}) {
  return [
    assistantControllerProvider.overrideWith(
      (ref) => AssistantController.forTest(db, _OfflineChannelForTest(),
          depsFactory: depsFactory),
    ),
    appDatabaseProvider.overrideWith((ref) => Future.value(db)),
  ];
}

class _OfflineChannelForTest implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    throw StateError('offline test channel');
  }
}

/// 从 entries[index] 向上找最近的 UserBubble.text。
String? _findPriorUserBubble(List<ChatEntry> entries, int fromIndex) {
  for (var i = fromIndex - 1; i >= 0; i--) {
    if (entries[i] is UserBubble) {
      return (entries[i] as UserBubble).text;
    }
  }
  return null;
}

/// 长按菜单底部弹出（复制/编辑重发/重试）。
/// [busy] 控制器繁忙时禁用编辑/重试。
void _showBubbleMenu({
  required BuildContext context,
  required String text,
  required bool busy,
  bool isUserBubble = false,
  void Function()? onRetry,
  void Function(String)? onEdit,
}) {
  showModalBottomSheet(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.copy),
            title: const Text('复制'),
            onTap: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(ctx);
            },
          ),
          if (isUserBubble && onEdit != null)
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('编辑重发'),
              enabled: !busy,
              onTap: () {
                Navigator.pop(ctx);
                onEdit(text);
              },
            ),
          if (!isUserBubble && onRetry != null)
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('重试'),
              enabled: !busy,
              onTap: () {
                Navigator.pop(ctx);
                onRetry();
              },
            ),
        ],
      ),
    ),
  );
}

/// 气泡下方图标行。
/// [icons] 图标列表：[(icon, tooltip, onTap)]。
Widget _bubbleIconRow(BuildContext context, List<(IconData, String, VoidCallback?)> icons) {
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < icons.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          IconButton(
            icon: Icon(icons[i].$1, size: 16, color: scheme.onSurfaceVariant.withValues(alpha: 0.6)),
            tooltip: icons[i].$2,
            onPressed: icons[i].$3,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 24),
            padding: EdgeInsets.zero,
          ),
        ],
      ],
    ),
  );
}

/// 折叠摘要行描述（T5 P10）：turn=轮次序号（第 k 个 UserBubble）；
/// pills/imgs=被折叠的 StatusPill 数与 ImagesRow 照片总数。
class _FoldRow {
  const _FoldRow(this.turn, this.pills, this.imgs);
  final int turn;
  final int pills;
  final int imgs;
}

/// A1-2b / S2：会话尾部（末条 UserBubble 之后）是否带中断披露行。
/// 两种中断披露都算：进程重启后写入的恢复小字，以及本轮中断/停止收尾时写入的
/// 终态说明；后续又有新提问说明已恢复，不再自动滚底。
bool hasTrailingInterruptedNote(List<ChatEntry> entries) {
  final lastUser = entries.lastIndexWhere((e) => e is UserBubble);
  if (lastUser < 0) return false;
  for (var i = lastUser + 1; i < entries.length; i++) {
    final e = entries[i];
    if (e is UserBubble) return false;
    if (e is SystemNoteEntry &&
        (e.text == kRecoveredInterruptedNote ||
            e.text == kInterruptedFinalNote)) {
      return true;
    }
  }
  return false;
}

/// 展示档位唯一真源（同分类页）：只读偏好、不触发出站。
/// 本地档助手对话入口整体禁用，避免先邀请提问再被控制器拒绝。
final assistantDisplayModeProvider =
    FutureProvider<ActiveMode>((ref) => ActiveModePrefs.displayCurrent());

class AssistantPage extends ConsumerStatefulWidget {
  const AssistantPage({super.key});

  @override
  ConsumerState<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends ConsumerState<AssistantPage> {
  final _scrollController = ScrollController();
  int _lastEntryCount = 0;
  // A1-2b：上次构建时看到的会话身份；变化=首次展示或切回，中断披露行
  // 若在该会话尾部必须落屏（强制滚底一次，普通会话零影响）。
  String? _lastSessionId;
  bool _pinBarDismissed = false;
  // X1：本轮内用户是否在聊天列表上触摸上滑——上滑过则轮末不夺位。
  bool _userScrolledAway = false;
  // #256：键盘 inset 增大沿检测——此前每个重建帧（含流式 pill 更新）都排
  // 一次滚底动画，键盘开着时动画永不收敛，用户无法上滑。
  double _lastBottomInset = 0;
  // T5 折叠（P10）：完成轮次中间条目默认折叠，按轮次序号记忆展开态。
  // 页级易失状态：切会话/重进页/恢复旧会话一律回默认折叠，blob 零改动。
  final Set<int> _expandedTurns = <int>{};

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onChatScroll);
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onChatScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom({bool force = false}) {
    // #134：排进 post-frame 的回调可能在页面卸载后才跑，先守 mounted。
    if (!mounted) return;
    if (_scrollController.hasClients) {
      // Post-frame callback ensures we read maxScrollExtent after current layout pass
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => _jumpToEnd(force: force, beats: force ? 4 : 1));
    }
  }

  /// S2c：ListView.builder 懒构建——从远处跳过去时量到的「末尾」是估算值，
  /// 末尾条目补建后真实长度还会变长；离真实末尾超过 120px 时后续近底跟随会
  /// 全被守卫拒掉。强制落底隔帧再跳，直到长度不再变或用完拍数。
  void _jumpToEnd({required bool force, required int beats}) {
    if (!mounted || !_scrollController.hasClients) return;
    // T5 近底守卫：用户回看历史（距底 >120px）时新消息不夺走滚动位；
    // A1 钉条点击是显式「带我去」动作，传 force 才越过守卫。
    final pos = _scrollController.position;
    if (!force && pos.maxScrollExtent - pos.pixels > 120) return;
    final before = pos.maxScrollExtent;
    _scrollController.jumpTo(before);
    if (!force || beats <= 1) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.position.maxScrollExtent == before) return;
      _jumpToEnd(force: true, beats: beats - 1);
    });
  }

  void _onChatScroll() {
    if (!mounted || !_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final atBottom = pos.maxScrollExtent - pos.pixels <= 120;
    if (_pinBarDismissed && atBottom) {
      setState(() => _pinBarDismissed = false);
    } else if (!_pinBarDismissed) {
      // 滚离底部时重建，让钉条出现；回到底部时重建让它收起。
      setState(() {});
    }
  }

  Future<void> _confirmClear(BuildContext context) async {
    final notifier = ref.read(assistantControllerProvider.notifier);
    // A6：clearChat 保持同一 sessionId，activeSessionId 监听钩不到；
    // 两条确认路径（无撤销卡免弹窗/弹窗确认）都要显式复位展开态。
    void confirmedClear() {
      notifier.clearChat();
      _expandedTurns.clear();
    }

    if (!notifier.hasUndoableCards) {
      confirmedClear();
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空会话？'),
        content: const Text(
            '清空会话后，本轮清理与改名/移出相册的「撤销」按钮会消失；已删除的照片仍在回收站、30 天内可在回收站恢复，改名/移出相册的结果会保留但需重新问我才能撤销。\n'
            // #45：清空不会清掉派生的 agent_memory（忽略指纹行）——如实披露。
            '近 7 天内「忽略清理建议」的会话记忆会保留，到期自动清除。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清空')),
        ],
      ),
    );
    if (ok == true) confirmedClear();
  }

  Future<void> _openSessions(BuildContext context) async {
    final notifier = ref.read(assistantControllerProvider.notifier);
    await showModalBottomSheet<void>(
      context: context,
      // 65% 屏高定高弹层（isScrollControlled 才能超过默认 9/16 上限）：
      // 列表内滚，新建行钉列表外；拖拽关闭已禁（固定高度选择器，
      // 钉住的操作行上误滑不应连带关层）
      enableDrag: false,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.65,
          child: Column(children: [
            const Padding(
                padding: EdgeInsets.all(12), child: Text('会话')),
            // 新建行钉在列表外（兄弟节点）：会话再多不用滚到底才能开新会话
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('新建会话'),
              onTap: () {
                Navigator.pop(ctx);
                if (!ref.read(assistantControllerProvider).busy) {
                  ref.read(pendingPhotoReferenceProvider.notifier).state = null;
                }
                notifier.newSession();
              },
            ),
            Expanded(
              child: Consumer(builder: (ctx, ref, _) {
                final st = ref.watch(assistantControllerProvider);
                return ListView(
                  children: [
                    for (final s in st.sessions)
                      ListTile(
                        leading: Icon(
                          s.id == st.activeSessionId
                              ? Icons.chat_bubble
                              : Icons.chat_bubble_outline,
                        ),
                        title: Text(s.title.isEmpty ? '新会话' : s.title),
                        subtitle: Text(_fmtTime(s.updatedAt)),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 20),
                            tooltip: '改名',
                            onPressed: () => _renameDialog(ctx, notifier, s),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline, size: 20),
                            tooltip: '删除',
                            onPressed: () =>
                                _confirmDeleteSession(ctx, notifier, s),
                          ),
                        ]),
                        onTap: () {
                          Navigator.pop(ctx);
                          if (!ref.read(assistantControllerProvider).busy) {
                            ref
                                .read(pendingPhotoReferenceProvider.notifier)
                                .state = null;
                          }
                          notifier.switchSession(s.id);
                        },
                      ),
                  ],
                );
              }),
            ),
          ]),
        ),
      ),
    );
  }

  String _fmtTime(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  Future<void> _renameDialog(
      BuildContext ctx, AssistantController notifier, AgentSessionRow s) async {
    final ctrl = TextEditingController(text: s.title);
    final name = await showDialog<String>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: const Text('会话改名'),
        content: TextField(controller: ctrl, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx), child: const Text('取消')),
          FilledButton(
              onPressed: () {
                // #324：空/全空白名按取消处理——此前回传空串落到控制器
                // 静默 no-op，用户点「确定」却毫无反馈。
                final t = ctrl.text.trim();
                Navigator.pop(dctx, t.isEmpty ? null : t);
              },
              child: const Text('确定')),
        ],
      ),
    );
    if (name != null) notifier.renameSession(s.id, name);
  }

  Future<void> _confirmDeleteSession(BuildContext sheetCtx,
      AssistantController notifier, AgentSessionRow s) async {
    final isActive = s.id == ref.read(assistantControllerProvider).activeSessionId;
    final extra = notifier.hasExecutedUndoableCardsInSession(s.id)
        ? '\n这段对话里的清理/改名/移出撤销按钮会随会话永久删除；照片仍在回收站，改名与移出结果保留但无法从卡片撤销。'
        : '';
    final ok = await showDialog<bool>(
      context: sheetCtx,
      builder: (dctx) => AlertDialog(
        title: const Text('删除会话？'),
        content: Text('删除后这段对话无法恢复（已清理照片不受影响）。$extra'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok == true) {
      notifier.deleteSession(s.id);
      if (isActive && sheetCtx.mounted) {
        Navigator.pop(sheetCtx);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(assistantControllerProvider);
    // B1-3：本地档入口前置披露；读取中按云端展示（与分类页同款良性读取）。
    final localMode = ref.watch(assistantDisplayModeProvider).value ==
        ActiveMode.local;
    // A1-2b：会话身份变化沿（首帧/切回）且尾部带中断披露 → 排一次强制
    // 滚底；必须在 post-frame 排（首帧 scroll controller 尚无 client），
    // force 越过 T5 近底守卫（长会话开屏就在远离末尾的位置）。
    if (_lastSessionId != state.activeSessionId) {
      _lastSessionId = state.activeSessionId;
      if (hasTrailingInterruptedNote(state.entries)) {
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _scrollToBottom(force: true));
      }
    }
    // A6：会话身份变化（切换/新建/删除激活）统一回默认折叠——页级
    // _expandedTurns 是易失状态，跟着当前会话走。clearChat 保持同一
    // sessionId 监听钩不到，走 _confirmClear 的显式清。
    ref.listen(
        assistantControllerProvider.select((s) => s.activeSessionId),
        (_, _) => _expandedTurns.clear());

    // S2：新一轮开始（busy 假→真沿）=用户刚发话／点分组／重试／编辑重发，是显式
    // 「带我去」动作——强制滚底越过 T5 近底守卫（长会话停在上面时，此前整轮都
    // 在折叠线之下）。用 ref.listen 而不在 build 里比前后帧：监听按每次状态变更
    // 触发，一轮在同一帧内开始又结束（本地模式拒绝、即时失败）也不会漏。
    // 流式期间的上滑回看仍由守卫保护。X1：轮末把终答带入近底区，
    // 但本轮内用户在聊天列表上触摸上滑过则尊重其回看位置。
    ref.listen(assistantControllerProvider.select((s) => s.busy), (prev, next) {
      if (prev == false && next) {
        _userScrolledAway = false;
        _scrollToBottom(force: true);
      } else if (prev == true && !next && !_userScrolledAway) {
        _scrollToBottom(force: true);
      }
    });
    // 渲染行列表（T5 折叠）：entry 下标与折叠摘要行的扁平序列，
    // 折叠态变化/新条目到达都经本帧重算，ListView.builder 保持懒构建。
    final rows = _chatRows(state.entries, state.busy);
    // A1：仅 pending 确认卡在场且用户已滚离近底区时显示钉条；用户回到
    // 底部后自动收起，不必手动关。
    final hasPendingCard = state.entries.any((e) =>
        e is ConfirmCard && e.phase == CardPhase.pending);
    var atBottom = true;
    if (_scrollController.hasClients) {
      final pos = _scrollController.position;
      atBottom = pos.maxScrollExtent - pos.pixels <= 120;
    }
    // 卡片/消息刚落位时 maxScrollExtent 才在布局后确定；下一帧复核一次，
    // 免得把「尚未量出可滚距离」误当成在底部而漏显钉条。
    if (hasPendingCard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        final pos = _scrollController.position;
        final realAtBottom = pos.maxScrollExtent - pos.pixels <= 120;
        if (realAtBottom != atBottom) setState(() {});
      });
    }
    final showPinBar = hasPendingCard && !atBottom && !_pinBarDismissed;

    // 新 entry 到达时滚底
    if (state.entries.length > _lastEntryCount) {
      _lastEntryCount = state.entries.length;
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }

    // 键盘弹出/抬升沿滚底（#256：只在 inset 增大沿触发一次，键盘保持
    // 打开期间的流式重建不再反复排动画）
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    if (bottomInset > _lastBottomInset && bottomInset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
    _lastBottomInset = bottomInset;

    if (state.evictedSessions > 0) {
      // 30MB 淘汰一次性提示（拍板③）：show 后清标志防重复
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // #135：页面可能在回调排队期间被卸载，不得再碰 context/ref。
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
              const SnackBar(content: Text('已清理最旧的会话（超出存储上限）')));
        ref.read(assistantControllerProvider.notifier).clearEvictedFlag();
      });
    }
    return Scaffold(
      appBar: AppBar(title: const Text('助手'), actions: [
        IconButton(
          icon: const Icon(Icons.forum_outlined),
          tooltip: '会话',
          onPressed: state.busy ? null : () => _openSessions(context),
        ),
        if (state.entries.isNotEmpty)
          IconButton(
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: '清空会话',
              // #89：busy 中清空会被控制器静默吞掉，按钮如实禁用
              // （「会话」入口同款守卫）。
              onPressed: state.busy ? null : () => _confirmClear(context)),
      ]),
      body: Column(children: [
        Expanded(
          child: state.entries.isEmpty
              ? _EmptyHint(localMode: localMode)
              : NotificationListener<ScrollUpdateNotification>(
                  // X1：只认聊天列表本体的触摸拖拽（depth==0 且
                  // dragDetails 非空）；嵌套缩略图横滑与程序跳底不算。
                  onNotification: (notification) {
                    if (notification.depth == 0 &&
                        notification.dragDetails != null) {
                      _userScrolledAway = true;
                    }
                    return false;
                  },
                  child: ListView.builder(
                    key: PageStorageKey('chat-${state.activeSessionId}'),
                    controller: _scrollController,
                    padding: const EdgeInsets.all(12),
                    itemCount: rows.length,
                    itemBuilder: (_, i) {
                      final r = rows[i];
                      if (r is _FoldRow) return _foldSummaryRow(context, r);
                      return _entry(context, state.entries, r as int);
                    },
                  ),
                ),
        ),
        if (showPinBar)
          SizedBox(
            width: double.infinity,
            child: TextButton.icon(
              icon: const Icon(Icons.arrow_downward, size: 16),
              label: const Text('有清理提案待确认，点此查看'),
              onPressed: () {
                setState(() => _pinBarDismissed = true);
                _scrollToBottom(force: true);
              },
            ),
          ),
        _InputBar(busy: state.busy, localMode: localMode),
      ]),
    );
  }

  /// A2-1：删除后续轮次前先二次确认，正文固定真源；取消零提交。
  static const String _dropTurnsBody =
      '发送后会删除这条消息之后的对话和卡片；已执行的清理撤销入口会消失，照片仍在回收站，30 天内可在回收站恢复。';

  Future<bool> _confirmDropTurns(BuildContext context, String title) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: const Text(_dropTurnsBody),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('继续编辑')),
        ],
      ),
    );
    return ok == true;
  }

  /// 编辑重发两站共享（气泡长按菜单 / 图标行）：弹编辑对话框，
  /// 非空且二次确认后才走 editAndResend；丢弃卡片提示如实。
  Future<void> _editAndResend(BuildContext context, String text, {int? userIndex}) async {
    final ctrl = TextEditingController(text: text);
    final newText = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑消息'),
        content: TextField(controller: ctrl, autofocus: true, maxLines: 4),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          // B1 批：空消息禁用发送（实时监听输入）——此前空白也 pop，
          // 上层 trim 后静默丢弃、对话框已关零反馈。
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: ctrl,
            builder: (context, value, _) => FilledButton(
              onPressed: value.text.trim().isEmpty
                  ? null
                  : () => Navigator.pop(ctx, ctrl.text),
              child: const Text('发送'),
            ),
          ),
        ],
      ),
    );
    if (newText != null && newText.trim().isNotEmpty) {
      if (!context.mounted || !await _confirmDropTurns(context, '编辑这条消息？')) return;
      final notifier = ref.read(assistantControllerProvider.notifier);
      // 保存被删条目（四类卡都算：分享卡/消歧卡同样会被丢弃）。
      final state = ref.read(assistantControllerProvider);
      final idx = userIndex ??
          state.entries.lastIndexWhere((e) => e is UserBubble && e.text == text);
      if (idx >= 0 && idx < state.entries.length) {
        final dropped = state.entries.sublist(idx + 1);
        final hasCards = dropped.any((e) =>
            e is ConfirmCard || e is OrganizeCard ||
            e is ShareCard || e is DisambigCard);
        if (hasCards && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('已丢弃之后的卡片')));
        }
      }
      await notifier.editAndResend(text, newText, userIndex: userIndex);
    }
  }

  /// A2-1：重试图标与长按菜单共用同一确认层。
  Future<void> _retryFrom(BuildContext context, String text, int assistantIndex) async {
    if (!context.mounted || !await _confirmDropTurns(context, '重试这条消息？')) return;
    if (!context.mounted) return;
    await ref.read(assistantControllerProvider.notifier)
        .retryFrom(text, assistantIndex: assistantIndex);
  }

  /// 会话流 → 渲染行列表（T5 折叠，P10，纯视图层：entry 模型/blob 零改动）。
  /// 行元素 = int（entry 下标，直渲染）或 _FoldRow（折叠摘要行）。
  /// 轮次 = UserBubble 起、下一 UserBubble 止；完成轮次把末条助手气泡
  /// 之前的 pill/图行/中间气泡折进摘要行，但轮内最后一个 ImagesRow 永远
  /// 豁免（终答正文引用的图行必须留在屏上）；卡、末条气泡及其后条目恒展开；
  /// busy 的在飞末轮永不折叠；首轮前的孤儿条目无轮次归属，原样渲染。
  List<Object> _chatRows(List<ChatEntry> entries, bool busy) {
    final rows = <Object>[];
    final starts = <int>[
      for (var i = 0; i < entries.length; i++)
        if (entries[i] is UserBubble) i,
    ];
    for (var i = 0; i < (starts.isEmpty ? entries.length : starts.first); i++) {
      rows.add(i);
    }
    for (var k = 0; k < starts.length; k++) {
      final s = starts[k];
      final end = k + 1 < starts.length ? starts[k + 1] : entries.length;
      rows.add(s); // 用户气泡恒渲染
      var lastBubble = -1;
      var lastImagesRow = -1;
      for (var i = s + 1; i < end; i++) {
        if (entries[i] is AssistantBubble) lastBubble = i;
        if (entries[i] is ImagesRow) lastImagesRow = i;
      }
      // 无助手气泡的轮次（中断残留）折到轮末；有则只折末条气泡之前的。
      final foldEnd = lastBubble >= 0 ? lastBubble : end;
      // B2-3：被建议引用的图行与末图行同款豁免——引用的是「上面第 N 张」，
      // 图行被折走就指不到。只豁免被本轮 SuggestActionEntry 引用的行。
      final suggestedRowIds = <String>{
        for (final e in entries.skip(s + 1).take(end - s - 1))
          if (e is SuggestActionEntry) ...e.photoIds,
      };
      final referencedImagesRows = <int>{
        for (var i = s + 1; i < foldEnd; i++)
          if (entries[i] is ImagesRow &&
              (entries[i] as ImagesRow).photoIds.any(suggestedRowIds.contains))
            i,
      };
      final foldSet = <int>{};
      var pills = 0, imgs = 0;
      for (var i = s + 1; i < foldEnd; i++) {
        // 统一规则：轮内最后一个 ImagesRow 永不折（终答正文引用的图行
        // 必须留在屏上）。同帧合并形态（末图行在末气泡后）本就在 foldEnd
        // 之外，此处跳过对其自然退化为现状，无需特判。
        if (i == lastImagesRow || referencedImagesRows.contains(i)) continue;
        final e = entries[i];
        if (e is StatusPill || e is ImagesRow || e is AssistantBubble) {
          foldSet.add(i);
          if (e is StatusPill) pills++;
          if (e is ImagesRow) imgs += e.photoIds.length;
        }
      }
      if (foldSet.isEmpty || (busy && k == starts.length - 1)) {
        for (var i = s + 1; i < end; i++) {
          rows.add(i);
        }
        continue;
      }
      rows.add(_FoldRow(k, pills, imgs));
      if (_expandedTurns.contains(k)) {
        for (var i = s + 1; i < end; i++) {
          rows.add(i);
        }
      } else {
        for (var i = s + 1; i < end; i++) {
          if (!foldSet.contains(i)) rows.add(i);
        }
      }
    }
    return rows;
  }

  /// 折叠摘要行，四象限对称措辞（各子句仅在其计数 >0 时出现）：
  /// 双正「过程 N 条 · 展示 M 张」；仅条数「过程 N 条」；
  /// 仅图「展示 M 张」；双零「过程已折叠」。后缀明说「展开剩余 M 张/收起」
  /// （无被折图行时退「展开过程」）——U5 反馈「藏起来的结果拿不到」，
  /// 单箭头不够可发现；文案只影响视图，展开态仍走 _expandedTurns。
  Widget _foldSummaryRow(BuildContext context, _FoldRow r) {
    final expanded = _expandedTurns.contains(r.turn);
    final base = switch ((r.pills > 0, r.imgs > 0)) {
      (true, true) => '过程 ${r.pills} 条 · 展示 ${r.imgs} 张',
      (true, false) => '过程 ${r.pills} 条',
      (false, true) => '展示 ${r.imgs} 张',
      (false, false) => '过程已折叠',
    };
    return Align(
      alignment: Alignment.centerLeft,
      child: Semantics(
        button: true,
        label: expanded ? '收起本轮过程' : '展开本轮过程',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() {
            expanded
                ? _expandedTurns.remove(r.turn)
                : _expandedTurns.add(r.turn);
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text.rich(
              TextSpan(
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                children: [
                  ...numeralSpans(base, AppType.countNum),
                  TextSpan(
                    text: expanded
                        ? ' · 收起 ▾'
                        : (r.imgs > 0
                            ? ' · 展开剩余 ${r.imgs} 张 ▸'
                            : ' · 展开过程 ▸'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _entry(BuildContext context, List<ChatEntry> entries, int index) {
    final e = entries[index];
    final scheme = Theme.of(context).colorScheme;
    // #132：卡片动作此前只在 build 期按 phase 门控——闭包里的 phase 可能
    // 已过期。busy 中一律不放行（控制器 #176 相位门之外的第二道闸）。
    final busy = ref.read(assistantControllerProvider).busy;
    switch (e) {
      case UserBubble(:final text):
        // 判断是否为最后一条用户气泡
        final isLastUserBubble = !entries.skip(index + 1).any((e) => e is UserBubble);
        return Align(
          alignment: Alignment.centerRight,
          child: GestureDetector(
            onLongPress: () => _showBubbleMenu(
              context: context,
              text: text,
              busy: ref.read(assistantControllerProvider).busy,
              isUserBubble: true,
              onEdit: ref.read(assistantControllerProvider).busy
                  ? null
                  : (t) => _editAndResend(context, t, userIndex: index),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Container(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(AppRadius.m),
                  ),
                  child: Text(text),
                ),
                if (isLastUserBubble)
                  _bubbleIconRow(context, [
                    (Icons.copy_outlined, '复制', () {
                      Clipboard.setData(ClipboardData(text: text));
                    }),
                    (Icons.edit_outlined, '编辑', ref.read(assistantControllerProvider).busy
                        ? null
                        : () => _editAndResend(context, text, userIndex: index)),
                  ]),
              ],
            ),
          ),
        );
      case AssistantBubble(:final text):
        // 从 entries 向上找最近 UserBubble.text
        final userText = _findPriorUserBubble(entries, index);
        // 判断是否为最后一条助手气泡
        final isLastAssistantBubble = !entries.skip(index + 1).any((e) => e is AssistantBubble);
        // 重试回调单次计算双传（菜单 + 图标行）
        final VoidCallback? onRetry = ref.read(assistantControllerProvider).busy
            ? null
            : (userText != null
                ? () => _retryFrom(context, userText, index)
                : null);
        return Align(
          alignment: Alignment.centerLeft,
          child: GestureDetector(
            onLongPress: () => _showBubbleMenu(
              context: context,
              text: text,
              busy: ref.read(assistantControllerProvider).busy,
              onRetry: onRetry,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(AppRadius.m),
                  ),
                  child: MarkdownBody(
                    data: text,
                    selectable: false,
                    // 回答里的图片语法一律不渲染：默认 imageBuilder 会对
                    // 模型写出的 http(s) 地址直接发请求（库内 OCR 文字可诱导）。
                    sizedImageBuilder: (_) => const SizedBox.shrink(),
                    styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
                      p: Theme.of(context).textTheme.bodyMedium,
                      code: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                      ),
                      codeblockDecoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
                if (isLastAssistantBubble)
                  _bubbleIconRow(context, [
                    (Icons.copy_outlined, '复制', () {
                      Clipboard.setData(ClipboardData(text: text));
                    }),
                    (Icons.refresh, '重试', onRetry),
                  ]),
              ],
            ),
          ),
        );
      case StatusPill(:final label, :final step, :final elapsedSec):
        // #101：带步数的 pill 是轮内瞬态；会话 blob 可能把它连同步数存下，
        // 恢复后 busy=false 仍渲染「第 N 步 · 已 Ns」的冻结假进度。根修
        // （控制器激活时剥离瞬态 pill）不归本文件，渲染层兜底不上屏。
        if (step != null && !busy) return const SizedBox.shrink();
        final suffix = step == null
            ? ''
            : '（第 $step 步 · 已 ${elapsedSec ?? 0}s）';
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text.rich(
              TextSpan(
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.primary),
                children: numeralSpans(label + suffix, AppType.countNum),
              ),
            ),
          ),
        );
      case ImagesRow(:final photoIds):
        final db = ref.watch(appDatabaseProvider).valueOrNull;
        if (db == null) {
          // 库未就绪/打不开：旧代码 db! 炸 build，全局错误页接管成
          // 「启动时遇到问题，请重启应用」——既误导（会话流还在）且重启治不了。
          return Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('资料库不可用，无法显示照片',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.error)),
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: ImagesRowWidget(
            photoIds: photoIds,
            db: db,
            onTap: (id, ids, index) {
              context.pushNamed('photoDetail',
                  pathParameters: {'id': id},
                  extra: PhotoDetailContext(ids: ids, initialIndex: index));
            },
          ),
        );
      case ConfirmCard(:final proposal, :final phase, :final selIds, :final executedIds, :final viewedCount):
        final pending = phase == CardPhase.pending && !busy;
        return _ConfirmCardView(
            proposal: proposal,
            phase: phase,
            selIds: selIds,
            executedIds: executedIds,
            viewedCount: viewedCount,
            onExecute: pending
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .executeProposal(proposal)
                : null,
            onUndo: phase == CardPhase.executed
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .undoProposal(proposal)
                : null,
            onReviewAll: pending
                ? (ids) => ref
                    .read(assistantControllerProvider.notifier)
                    .executeProposalIds(proposal, ids)
                : null,
            onSelectionChanged: pending
                ? (ids) => ref
                    .read(assistantControllerProvider.notifier)
                    .setCardSelection(proposal, ids)
                : null,
            onIgnore: pending
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .ignoreProposal(proposal)
                : null,
            onUndoIgnore: phase == CardPhase.ignored
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .undoIgnore(proposal)
                : null,
            onReopen: phase == CardPhase.ignored
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .reopenIgnoredProposal(proposal)
                : null,
          );
      case OrganizeCard(:final proposal, :final phase):
        return _OrganizeCardView(
            proposal: proposal,
            phase: phase,
            onExecute: phase == CardPhase.pending && !busy
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .executeOrganizeProposal(proposal)
                : null,
            onIgnore: phase == CardPhase.pending && !busy
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .ignoreOrganizeProposal(proposal)
                : null,
            onUndo: phase == CardPhase.executed &&
                    (proposal.action == 'rename' ||
                        proposal.action == 'remove_from_album')
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .undoOrganizeProposal(proposal)
                : null,
          );
      case ShareCard(:final proposal, :final phase,
          :final thumbFallback, :final skipped):
        // A7/M1：与 ConfirmCard/OrganizeCard 同款第二道闸——busy 中不放行。
        return _ShareCardView(
            proposal: proposal,
            phase: phase,
            thumbFallback: thumbFallback,
            skipped: skipped,
            onShare: phase == CardPhase.pending && !busy
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .executeShareProposal(proposal)
                : null,
            onIgnore: phase == CardPhase.pending && !busy
                ? () => ref
                    .read(assistantControllerProvider.notifier)
                    .ignoreShareProposal(proposal)
                : null,
          );
      case DisambigCard(:final groups, :final phase):
        return DisambigCardView(
            groups: groups,
            phase: phase,
            actionable: phase == CardPhase.pending && !busy,
            onChoose: (groupIndex) => ref
                .read(assistantControllerProvider.notifier)
                .chooseDisambigGroup(
                    DisambigCard(groups, phase), groupIndex));
      case SystemNoteEntry(:final text):
        // v4 系统披露小字：muted 弱样式，与建议行同款左对齐；数字走 Fraunces 数字槽
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text.rich(
              TextSpan(
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant),
                children: numeralSpans(text, AppType.countNum),
              ),
            ),
          ),
        );
      case SuggestActionEntry(:final line, :final photoIds, :final albumName):
        // B2-3：建议行=一次采纳入口。busy 或旧行（缺 ids）只读不可点；
        // 点击注入一次性事实（id 只走 wire），是否建册仍由模型调 organize。
        final canAdopt = !busy && photoIds.isNotEmpty && albumName.isNotEmpty;
        return Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: canAdopt
                ? () {
                    final nonce = newDisambigFactNonce();
                    ref.read(assistantControllerProvider.notifier)
                        .sendWithInjectedFacts(
                      '按刚才的建议建册',
                      suggestFactText(albumName, photoIds, nonce),
                    );
                  }
                : null,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text.rich(
              TextSpan(
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(
                        color: canAdopt
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurfaceVariant),
                children: numeralSpans(line, AppType.countNum),
              ),
            ),
          ),
        );
    }
  }
}

class _EmptyHint extends ConsumerWidget {
  const _EmptyHint({required this.localMode});
  final bool localMode;

  static const _quickPrompts = [
    '帮我找重复照片',
    '清理一下截图',
    '把上个月的照片整理成相册',
    '库里现在有多少张照片？',
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final greetingAsync = ref.watch(libraryGreetingProvider);
    final greeting = greetingAsync.valueOrNull;
    final isEmptyLibrary =
        greeting != null && greetingIsEmptyLibrary(greeting);
    // #89：busy 中 send 是静默 no-op，快捷提问 chip 如实禁用。
    final busy = ref.watch(assistantControllerProvider.select((s) => s.busy));
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          greetingAsync.when(
            loading: () => const Shimmer(
              child: SizedBox(height: 20, width: 240),
            ),
            error: (error, stack) =>
                const Text('资料库暂不可用，请重开 App 或稍后再试'),
            data: (greeting) => Text(greeting,
                style: Theme.of(context).textTheme.titleMedium),
          ),
          const SizedBox(height: 20),
          if (isEmptyLibrary)
            ActionChip(
              label: const Text('去相册页扫描'),
              onPressed: busy ? null : () => context.go('/'),
            )
          else if (!localMode) ...[
            Text('点一下，直接问：',
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in _quickPrompts)
                  ActionChip(
                    label: Text(p),
                    onPressed: busy
                        ? null
                        : () => ref
                            .read(assistantControllerProvider.notifier)
                            .send(p),
                  ),
              ],
            ),
          ],
        ]),
      ),
    );
  }
}

class _InputBar extends ConsumerStatefulWidget {
  const _InputBar({required this.busy, required this.localMode});
  final bool busy;
  final bool localMode;

  @override
  ConsumerState<_InputBar> createState() => _InputBarState();
}

class _InputBarState extends ConsumerState<_InputBar> {
  final _c = TextEditingController();
  PendingPhotoReference? _stagedRef;
  /// F1：按到达取用——每次 build 见到新到达的参照只排一次取用帧，
  /// 不按 (session,photo) 值去重（provider 被取走后会再次带入同一张）。
  bool _takeScheduled = false;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // B2-2：原子取一次 prefilled 与隐藏参照。草稿非空时文字原样保留，
    // 参照照样暂存给下次发送，预填丢弃（否则下次输入框空时又被回填）。
    final prefilled = ref.watch(prefilledPromptProvider);
    final sessionId = ref.watch(
        assistantControllerProvider.select((s) => s.activeSessionId));
    final adopted = prefilled.isNotEmpty && _c.text.isEmpty;
    final incoming = ref.watch(pendingPhotoReferenceProvider);
    if (incoming != null && !_takeScheduled) {
      _takeScheduled = true;
      // provider 写入必须离开 build 阶段（Riverpod 硬约束）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _takeScheduled = false;
        if (!mounted) return;
        final pending = takePhotoReference(ref, sessionId);
        // 同会话的参照一律暂存：草稿非空时照样随本次发送带走，不丢。
        if (pending != null) _stagedRef = pending;
      });
    }
    if (prefilled.isNotEmpty) {
      if (adopted) _c.text = prefilled;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // #136：页面可能已卸载，不得再碰 ref。
        if (!mounted) return;
        // #257：仅当 provider 仍是本帧消费的那条才清——期间新预填到达时
        // 留给下一轮消费，不再被本帧回调误抹。草稿非空时也清：未采纳的
        // 预填绝不能留在 provider 里等输入框变空后冒出来。
        if (ref.read(prefilledPromptProvider) == prefilled) {
          ref.read(prefilledPromptProvider.notifier).state = '';
        }
      });
    }

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        child: Row(children: [
          Expanded(
            child: TextField(
              controller: _c,
              minLines: 1,
              maxLines: 4,
              keyboardType: TextInputType.multiline,
              enabled: !widget.localMode,
              decoration: InputDecoration(
                hintText: widget.localMode
                    ? '本地模式下助手对话暂不可用，请切换到云端模式'
                    : '问我相册里的任何事…',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          Semantics(
            button: true,
            label: widget.busy ? '停止本轮 · 最长约 2 分钟' : '发送',
            child: IconButton(
              tooltip: widget.busy ? '停止本轮 · 最长约 2 分钟' : '发送',
              icon: widget.busy
                  ? const Icon(Icons.stop)
                  : const Icon(Icons.send),
              onPressed: widget.localMode
                  ? null
                  : widget.busy
                      ? () =>
                          ref.read(assistantControllerProvider.notifier).cancelRound()
                      : () => _send(_c.text),
            ),
          ),
        ]),
      ),
    );
  }

  void _send(String text) {
    if (text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请输入内容')));
      return;
    }
    // 详情页跳助手的一次性参照：只认当前会话，取走后走注入事实通道；
    // 异会话旧参照留着不清（会话切换处负责在空闲时清）。
    final notifier = ref.read(assistantControllerProvider.notifier);
    final pending = _stagedRef;
    _stagedRef = null;
    if (pending != null) {
      debugPrint('[agent] photo-ref staged=1');
      notifier.sendWithPhotoReference(text.trim(), pending.photoId);
    } else {
      debugPrint('[agent] photo-ref staged=0');
      notifier.send(text);
    }
    _c.clear();
  }
}

class _ConfirmCardView extends ConsumerStatefulWidget {
  const _ConfirmCardView(
      {required this.proposal,
      required this.phase,
      this.selIds,
      this.executedIds,
      this.viewedCount,
      required this.onExecute,
      required this.onUndo,
      this.onReviewAll,
      this.onSelectionChanged,
      this.onIgnore,
      this.onUndoIgnore,
      this.onReopen});
  final CleanupProposal proposal;
  final CardPhase phase;
  final List<String>? selIds;
  final List<String>? executedIds;
  final int? viewedCount;
  final VoidCallback? onExecute;
  final VoidCallback? onUndo;
  final void Function(List<String> ids)? onReviewAll;
  final void Function(List<String> ids)? onSelectionChanged;
  final VoidCallback? onIgnore;
  final VoidCallback? onUndoIgnore;
  final VoidCallback? onReopen;

  @override
  ConsumerState<_ConfirmCardView> createState() => _ConfirmCardViewState();
}

class _ConfirmCardViewState extends ConsumerState<_ConfirmCardView> {
  var _reasonExpanded = false;

  /// K3：「撤销忽略」点过之后置灰——卡相位不变（仍是已忽略），靠本标志让
  /// 按钮即时失效；相位变化（重开后再忽略）时复位，新指纹可再撤。
  var _ignoreLifted = false;

  @override
  void didUpdateWidget(covariant _ConfirmCardView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.phase != widget.phase) _ignoreLifted = false;
  }

  /// K3：撤销忽略=删屏蔽记录（控制器回调语义不变）+ 补一句提示，并让本卡
  /// 的按钮即时置灰——此前点了没有任何可见反馈。
  void _undoIgnore() {
    widget.onUndoIgnore?.call();
    setState(() => _ignoreLifted = true);
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已取消屏蔽：以后再清理时这一批还会出现')));
  }

  @override
  Widget build(BuildContext context) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    // K3：屏蔽记录还在才可点「撤销忽略」；记录不在（已点过/恢复出的会话里
    // 记录已被删）置灰。
    final ignoreActive = !_ignoreLifted &&
        (db?.agentMemory.get(ignoredFingerprintKey(widget.proposal)) != null);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (widget.viewedCount != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text.rich(
                TextSpan(
                  style: Theme.of(context).textTheme.bodySmall,
                  children: numeralSpans(
                      '已查看 ${widget.viewedCount} 张', AppType.countNum),
                ),
              ),
            ),
          Text.rich(
            TextSpan(
              style: Theme.of(context).textTheme.titleSmall,
              children: numeralSpans(
                  '找到 ${widget.proposal.photoIds.length} 张照片，建议删除',
                  AppType.countNum),
            ),
          ),
          const SizedBox(height: 4),
          Text('理由：${widget.proposal.reason}',
              maxLines: _reasonExpanded ? null : 3,
              overflow: _reasonExpanded ? null : TextOverflow.ellipsis),
          if (widget.proposal.reason.length > 60)
            TextButton(
              onPressed: () => setState(() => _reasonExpanded = !_reasonExpanded),
              child: Text(_reasonExpanded ? '收起' : '展开全文'),
            ),
          if (widget.phase == CardPhase.pending &&
              widget.proposal.keepIds.isNotEmpty) ...[
            const SizedBox(height: 4),
            // 单项卡没有可比对象：比较状态理由无处成立，直接省掉该行。
            if (widget.proposal.photoIds.length > 1)
              Builder(builder: (context) {
                final keepId = widget.proposal.keepIds.first;
                final reason = widget.proposal.keepReasons[keepId];
                final idx = widget.proposal.photoIds.indexOf(keepId);
                if (idx < 0 || reason == null) return const SizedBox.shrink();
                return Text.rich(
                  TextSpan(
                    style: Theme.of(context).textTheme.bodySmall,
                    children: [
                      const TextSpan(text: '建议保留：第 '),
                      ...numeralSpans('${idx + 1}', AppType.countNum),
                      TextSpan(text: ' 张（$reason）'),
                    ],
                  ),
                );
              }),
            if (widget.proposal.metadataPreview.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  widget.proposal.metadataPreview,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
          const SizedBox(height: 8),
          SizedBox(
            height: 104,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (final entry in widget.proposal.photoIds.take(6).indexed)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Semantics(
                      label: '第 ${entry.$1 + 1} 张照片，点击查看',
                      button: true,
                      child: GestureDetector(
                        onTap: () {
                          final id = entry.$2;
                          context.pushNamed('photoDetail',
                              pathParameters: {'id': id},
                              extra: PhotoDetailContext(
                                ids: widget.proposal.photoIds,
                                initialIndex:
                                    widget.proposal.photoIds.indexOf(id),
                              ));
                        },
                        child: SizedBox(
                          width: 104,
                          height: 104,
                          child: PhotoImage(
                              path: db?.photoMeta.findById(entry.$2)?.thumbPath,
                              cacheWidth: 128,
                              borderRadius: AppRadius.xs),
                        ),
                      ),
                    ),
                  ),
                if (widget.proposal.photoIds.length > 6)
                  if (widget.onReviewAll != null)
                    Center(
                      child: TextButton(
                        onPressed: () => context.pushNamed('photoGrid',
                            extra: PhotoGridArgs(
                                title: '清理复核',
                                photoIds: widget.proposal.photoIds,
                                mode: PhotoGridMode.review,
                                onConfirmDelete: widget.onReviewAll,
                                onSelectionChanged: widget.onSelectionChanged,
                                initialSelectedIds: widget.selIds)),
                        child: Text(
                            '查看全部 ${widget.proposal.photoIds.length} 张 →'),
                      ),
                    )
                  else
                    Center(
                      child: Text.rich(
                        TextSpan(
                          style: Theme.of(context).textTheme.bodySmall,
                          children: numeralSpans(
                              '还有 ${widget.proposal.photoIds.length - 6} 张',
                              AppType.countNum),
                        ),
                      ),
                    ),
              ]),
            ),
          ),
          if (widget.phase == CardPhase.pending &&
              widget.selIds != null &&
              widget.selIds!.length != widget.proposal.photoIds.length)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                  '已勾选 ${widget.selIds!.length}/${widget.proposal.photoIds.length} 张',
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          if (widget.phase == CardPhase.pending &&
              widget.proposal.photoIds.length > 1 &&
              widget.proposal.keepIds.isNotEmpty &&
              widget.onReviewAll != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: TextButton(
                onPressed: () => context.pushNamed('photoGrid',
                    extra: PhotoGridArgs(
                        title: '保留选择',
                        photoIds: widget.proposal.photoIds,
                        mode: PhotoGridMode.review,
                        onConfirmDelete: widget.onReviewAll,
                        onSelectionChanged: widget.onSelectionChanged,
                        initialSelectedIds: widget.selIds ??
                            widget.proposal.photoIds
                                .where((id) => !widget.proposal.keepIds.contains(id))
                                .toList())),
                child: const Text('保留选择'),
              ),
            ),
          const SizedBox(height: 8),
          switch (widget.phase) {
            CardPhase.pending => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FilledButton(
                      onPressed: widget.selIds != null && widget.selIds!.isEmpty
                          ? null
                          : widget.onExecute,
                      child: Text(widget.selIds != null && widget.selIds!.isEmpty
                          ? '先勾选要清理的照片'
                          : '删除 ${widget.selIds?.length ?? widget.proposal.photoIds.length} 张（可在回收站恢复）')),
                  OutlinedButton(
                      onPressed: widget.onIgnore, child: const Text('忽略')),
                ]),
            CardPhase.executed => Row(children: [
                const Icon(Icons.check_circle, color: Colors.green),
                const SizedBox(width: 4),
                Text('已执行 ${widget.executedIds?.length ?? widget.proposal.photoIds.length} 张'),
                TextButton(onPressed: widget.onUndo, child: const Text('撤销')),
              ]),
            CardPhase.undone => Text(widget.executedIds != null
                ? '已撤销（本次实际恢复 ${widget.executedIds!.length} 张；未勾选的照片本就没删）'
                : '已撤销（照片已恢复）'),
            CardPhase.failed => const Text('本轮未完成，提案未执行'),
            CardPhase.closed => const Text('已结束（恢复照片请到回收站）'),
            CardPhase.ignored => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('已忽略',
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 4),
                  // K3：Wrap 取代 Row——大字号下两钮换行而不是溢出；「撤销忽略」
                  // 用默认描边色（不再是 error 红），按屏蔽记录是否存在可点。
                  Wrap(spacing: 8, runSpacing: 4, children: [
                    FilledButton.tonal(
                        onPressed: widget.onReopen, child: const Text('恢复提案')),
                    OutlinedButton(
                        onPressed: ignoreActive ? _undoIgnore : null,
                        child: const Text('撤销忽略')),
                  ]),
                ]),
          },
        ]),
      ),
    );
  }
}

class _OrganizeCardView extends StatelessWidget {
  const _OrganizeCardView(
      {required this.proposal, required this.phase,
       this.onExecute, this.onIgnore, this.onUndo});
  final OrganizeProposal proposal;
  final CardPhase phase;
  final VoidCallback? onExecute;
  final VoidCallback? onIgnore;
  final VoidCallback? onUndo;

  @override
  Widget build(BuildContext context) {
    final isMerge = proposal.action == 'merge';
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('整理提案',
                      style: Theme.of(context).textTheme.titleSmall),
                  const Spacer(),
                  if (isMerge)
                    Icon(
                      Icons.warning_amber,
                      color: Theme.of(context).colorScheme.error,
                      size: 20,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(proposal.summary),
              if (isMerge ||
                  proposal.action == 'merge_persons' ||
                  proposal.action == 'split_person') ...[
                const SizedBox(height: 8),
                _PersonMemberThumbs(ids: proposal.memberPhotoIds),
                _PersonMemberThumbs(ids: proposal.dropMemberPhotoIds),
              ],
              const SizedBox(height: 8),
              switch (phase) {
                CardPhase.pending => Row(children: [
                    FilledButton(onPressed: onExecute, child: const Text('执行')),
                    const SizedBox(width: 8),
                    OutlinedButton(onPressed: onIgnore, child: const Text('取消')),
                  ]),
                CardPhase.executed => Row(children: [
                    const Icon(Icons.check_circle, color: Colors.green),
                    const SizedBox(width: 4),
                    const Text('已执行'),
                    if (onUndo != null) ...[
                      TextButton(onPressed: onUndo, child: const Text('撤销')),
                    ],
                  ]),
                CardPhase.undone => const Text('已撤销'),
                CardPhase.failed => const Text('本轮未完成'),
                CardPhase.closed => const Text('已结束（恢复照片请到回收站）'),
                CardPhase.ignored => Text('已取消',
                    style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant)),
              },
            ]),
      ),
    );
  }
}

/// 人物合并/拆分卡上的单边成员缩略图（Q2：展示字段不持久化）。
/// id 来自工具侧已按活照片过滤的展示字段；本处按 id 查活行的缩略图路径，
/// null/缺图走 PhotoImage 既有的 errorBuilder 占位，不新增出网。
class _PersonMemberThumbs extends ConsumerWidget {
  const _PersonMemberThumbs({required this.ids});
  final List<String>? ids;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    final candidates = ids ?? const <String>[];
    // 双保险：工具侧已按活照片过滤；页面再按 findLiveById 滤一次，
    // 软删成员不占缩略图位（缺失行同样不渲染）。
    final live = db == null
        ? candidates
        : candidates.where((id) => db.photoMeta.findLiveById(id) != null).toList();
    if (live.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text('该人物暂无可用照片',
            style: Theme.of(context).textTheme.bodySmall),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: SizedBox(
        height: 64,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final id in live)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: SizedBox(
                  width: 64,
                  height: 64,
                  child: PhotoImage(
                      path: db?.photoMeta.findLiveById(id)?.thumbPath,
                      cacheWidth: 128,
                      borderRadius: AppRadius.xs),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

/// 交付前窄化：消歧卡默认只占一行——中文原因披露 + 展开/收起文字钮；
/// 缩略图分组仅在展开后出现。点组仍走逐行 adapter 的 chooseDisambigGroup。
/// ignored/executed 卡默认折叠且不可点（phase!=pending 不给展开钮）。
class DisambigCardView extends ConsumerWidget {
  const DisambigCardView({
    super.key,
    required this.groups,
    required this.phase,
    required this.actionable,
    required this.onChoose,
  });

  final List<List<String>> groups;
  final CardPhase phase;
  final bool actionable;
  final void Function(int groupIndex) onChoose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(
                child: Text('$kDisambigReason 共 ${groups.length} 组',
                    style: Theme.of(context).textTheme.bodySmall),
              ),
              if (actionable)
                TextButton(
                  onPressed: () => _showDisambigGroups(context, db),
                  child: const Text('展开'),
                ),
            ]),
            if (phase != CardPhase.pending)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  switch (phase) {
                    CardPhase.executed => '已选组',
                    CardPhase.undone => '已撤销',
                    CardPhase.ignored => '已忽略',
                    CardPhase.failed => '本轮未完成',
                    CardPhase.closed => '已结束（恢复照片请到回收站）',
                    CardPhase.pending => '',
                  },
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 展开后走底部弹层呈现分组缩略图——默认一行，不再半屏占位。
  void showDisambigGroupsForTest(BuildContext context, AppDatabase? db) =>
      _showDisambigGroups(context, db);

  void _showDisambigGroups(BuildContext context, AppDatabase? db) {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var g = 0; g < groups.length; g++) ...[
                  Text.rich(
                    TextSpan(
                      style: Theme.of(sheetContext).textTheme.titleSmall,
                      children: numeralSpans('第 ${g + 1} 组', AppType.countNum),
                    ),
                  ),
                  if (db == null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text('资料库不可用，无法显示照片',
                          style: Theme.of(sheetContext)
                              .textTheme
                              .bodySmall
                              ?.copyWith(
                                  color: Theme.of(sheetContext)
                                      .colorScheme
                                      .error)),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: ImagesRowWidget(
                        photoIds: groups[g],
                        db: db,
                        // E2/#58：UI actionable 闸——busy/executed 下点缩略图
                        // 不得调用 onChoose（controller 双闸是第二道防线）。
                        onTap: (id, ids, index) {
                          if (!actionable) return;
                          Navigator.of(sheetContext).pop();
                          onChoose(g);
                        },
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ShareCardView extends ConsumerWidget {
  const _ShareCardView(
      {required this.proposal, required this.phase,
      this.thumbFallback = 0, this.skipped = 0,
      this.onShare, this.onIgnore});
  final ShareProposal proposal;
  final CardPhase phase;
  final int thumbFallback;
  final int skipped;
  final VoidCallback? onShare;
  final VoidCallback? onIgnore;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text.rich(
                TextSpan(
                  style: Theme.of(context).textTheme.titleSmall,
                  children: numeralSpans(
                      '分享照片（${proposal.photoIds.length} 张，原图）',
                      AppType.countNum),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 104,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: [
                    for (final entry in proposal.photoIds.take(6).indexed)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Semantics(
                          label: '第 ${entry.$1 + 1} 张照片，点击查看',
                          button: true,
                          child: GestureDetector(
                            onTap: () {
                              final id = entry.$2;
                              context.pushNamed('photoDetail',
                                  pathParameters: {'id': id},
                                  extra: PhotoDetailContext(
                                    ids: proposal.photoIds,
                                    initialIndex: proposal.photoIds.indexOf(id),
                                  ));
                            },
                            child: SizedBox(
                              width: 104,
                              height: 104,
                              child: PhotoImage(
                                  path: db?.photoMeta.findById(entry.$2)?.thumbPath,
                                  cacheWidth: 128,
                                  borderRadius: AppRadius.xs),
                            ),
                          ),
                        ),
                      ),
                    if (proposal.photoIds.length > 6)
                      Center(
                        child: Text.rich(
                          TextSpan(
                            style: Theme.of(context).textTheme.bodySmall,
                            children: numeralSpans(
                                '还有 ${proposal.photoIds.length - 6} 张',
                                AppType.countNum),
                          ),
                        ),
                      ),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              switch (phase) {
                CardPhase.pending => Row(children: [
                    FilledButton(onPressed: onShare, child: const Text('分享')),
                    const SizedBox(width: 8),
                    OutlinedButton(onPressed: onIgnore, child: const Text('忽略')),
                  ]),
                // M2：executed 语义=已调起面板，不谎称已发送。
                CardPhase.executed => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const Icon(Icons.check_circle, color: Colors.green),
                        const SizedBox(width: 4),
                        const Text('已调起分享面板'),
                      ]),
                      Text('是否发送由你在系统面板决定',
                          style: Theme.of(context).textTheme.bodySmall),
                      if (thumbFallback > 0)
                        Text('其中 $thumbFallback 张原图不可用，已用缩略图',
                            style: Theme.of(context).textTheme.bodySmall),
                      if (skipped > 0)
                        Text('已跳过 $skipped 张（已清理，或原图与缩略图都不可用）',
                            style: Theme.of(context).textTheme.bodySmall),
                    ]),
                CardPhase.undone => const Text('已撤销'),
                CardPhase.failed => const Text('本轮未完成，未调起分享'),
                CardPhase.closed => const Text('已结束（恢复照片请到回收站）'),
                CardPhase.ignored => Text('已忽略',
                    style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant)),
              },
            ]),
      ),
    );
  }
}
