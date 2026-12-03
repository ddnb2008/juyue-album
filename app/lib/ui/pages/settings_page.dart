import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/api_keys.dart';
import '../../core/config/app_config.dart';
import '../../core/utils/framework_error_log.dart';
import '../../features/local_mode/active_mode.dart';
import '../../features/pipeline/pipeline_controller.dart';
import '../../features/settings/model_mode_switch.dart';

import '../../features/enrich/enrich_controller.dart';
import '../../data/ocr/ocr_mode.dart';
import '../../data/ocr/ocr_perf.dart';
import '../../features/events/event_vlm_controller.dart';
import '../../features/scan/album_layout.dart';
import '../../features/scan/ingest_controller.dart'
    show albumMergeSettingsProvider, appDatabaseProvider;
import '../../features/search/search_controller.dart';
import '../tokens.dart';

/// 高级分组开关（按目录/按类型）——SharedPreferences 持久化
final advancedGroupingProvider = StateNotifierProvider<AdvancedGroupingNotifier, bool>((ref) {
  return AdvancedGroupingNotifier();
});

class AdvancedGroupingNotifier extends StateNotifier<bool> {
  static const _key = 'advanced_grouping';

  AdvancedGroupingNotifier() : super(false) {
    _load();
  }

  Future<void> _load() async {
    // #54：SP 通道故障保默认关闭，不裸抛。
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getBool(_key) ?? false;
    } catch (e) {
      debugPrint('[advanced-grouping] 偏好读取失败: $e');
    }
  }

  Future<void> set(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_key, value);
      state = value;
    } catch (e) {
      debugPrint('[advanced-grouping] 偏好写入失败: $e');
    }
  }
}

/// 上轮管线中断断点（2026-11-10 T5）：读 PipelineController 写入的
/// pipeline_stage_checkpoint，取 stage slug 供「上次整理未完成」行展示。
/// 无断点/JSON 损坏/形状不对/未知 slug 一律 null——设置页绝不因断点崩。
///
/// A-M3：判据与管线侧共用 [PipelineController.isKnownCheckpointStage]。
/// 此前两处各写一份内联解析，管线认空串而设置页隐藏空串，同一份 pref
/// 能同时呈现「什么都不显示」和「后台每次都在补跑」。共用纯函数后这种
/// 分叉不可能再出现。
final pipelineCheckpointStageProvider = FutureProvider<String?>((ref) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('pipeline_stage_checkpoint');
    if (raw == null) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return null;
    final stage = decoded['stage'];
    if (stage is! String || !PipelineController.isKnownCheckpointStage(stage)) {
      return null;
    }
    return stage;
  } catch (_) {
    return null;
  }
});

/// T7 管线诊断纯文本构造（可单测）：四组字段，缺数据写「暂无」。
/// 绝不写入任何照片名/OCR 原文/路径——只收阶段 slug、计数、秒数。
/// 末尾可带「最近框架异常」一节：仅类型名与栈前 5 帧（framework_error_log.dart）。
@visibleForTesting
String formatPipelineDiagnostics({
  Map<String, double>? durations,
  Map<String, dynamic>? checkpoint,
  List<Map<String, dynamic>>? recentErrors,
  required int photos,
  required int clusters,
  required int events,
  required String mode,
}) {
  final buf = StringBuffer()
    ..writeln('管线诊断')
    ..writeln('档位：$mode');
  if (durations == null || durations.isEmpty) {
    buf.writeln('阶段耗时：暂无');
  } else {
    final parts = durations.entries
        .map((e) => '${e.key}=${e.value.toStringAsFixed(1)}s')
        .join(' ');
    buf.writeln('阶段耗时：$parts');
  }
  final stage = checkpoint?['stage'];
  final failCount = checkpoint?['failCount'];
  buf.writeln('断点阶段：${stage is String && stage.isNotEmpty ? stage : '暂无'}');
  buf.writeln('连续失败：${failCount is int ? failCount : '暂无'}');
  buf.writeln('库内计数：照片 $photos / 簇 $clusters / 事件 $events');
  final errors = recentErrors ?? const <Map<String, dynamic>>[];
  if (errors.isEmpty) {
    buf.writeln('最近错误：暂无');
  } else {
    for (final e in errors.take(5)) {
      final s = e['stage'];
      buf.writeln('最近错误：${s is String ? s : '未知'} · ${e['reason'] ?? '执行失败'}');
    }
  }
  // E4/S12（2026-11-26）：最近框架异常——仅类型名与栈前 5 帧；缓冲为空不出此节。
  final framework = formatFrameworkErrors();
  if (framework.isNotEmpty) buf.writeln(framework);
  return buf.toString().trimRight();
}

/// 读取诊断所需快照（SP 耗时/断点/最近错误 + DB 计数 + 档位）。
Future<String> loadPipelineDiagnostics(WidgetRef ref) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    Map<String, double>? durations;
    Map<String, dynamic>? checkpoint;
    List<Map<String, dynamic>> recentErrors = const [];
    final durRaw = prefs.getString('pipeline_stage_durations');
    if (durRaw != null) {
      final d = jsonDecode(durRaw);
      if (d is Map<String, dynamic>) {
        durations = d.map((k, v) => MapEntry(k, (v as num).toDouble()));
      }
    }
    final cpRaw = prefs.getString('pipeline_stage_checkpoint');
    if (cpRaw != null) {
      final d = jsonDecode(cpRaw);
      if (d is Map<String, dynamic>) checkpoint = d;
    }
    final errRaw = prefs.getString('pipeline_recent_errors');
    if (errRaw != null) {
      final d = jsonDecode(errRaw);
      if (d is List) recentErrors = d.whereType<Map<String, dynamic>>().toList();
    }
    final db = await ref.read(appDatabaseProvider.future);
    final mode = await ActiveModePrefs.current() == ActiveMode.local ? '本地' : '云端';
    return formatPipelineDiagnostics(
      durations: durations,
      checkpoint: checkpoint,
      recentErrors: recentErrors,
      photos: db.photoMeta.count(),
      clusters: db.clusterDao.count(),
      events: db.eventDao.listEvents().length,
      mode: mode,
    );
  } catch (e) {
    // 任一读取失败都退化成有字段的「暂无」文本，不让按钮变成死键。
    return formatPipelineDiagnostics(
        photos: 0, clusters: 0, events: 0, mode: '暂无');
  }
}

/// 设置页（UI 改版 2026-09-02）：分组图标化 + 开发者小节。
///
/// MVP 范围：API Key 管理（占位）、隐私说明、清理入口、关于、
/// 开发者只读指标（预算/管线阶段）。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  int _modeRefreshToken = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          _Section(
            title: '本地模型',
            icon: Icons.download_outlined,
            children: [
              ModeSwitchTile(refreshToken: _modeRefreshToken),
              ListTile(
                leading: const Icon(Icons.cloud_off_outlined),
                // #85：此处不是隐私开关，只是模型管理入口——标题用无歧义
                // 名词。S1（2026-11-26）：当前档位由上方模式卡呈现，这里不再
                // 重复；副标题只说明两档各把照片发到哪里，口径与真实出网一致
                // （enrich 上传长边取 AppConfig.enrichUploadLongEdge；助手看图
                // 另发缩略图给对话模型；本地句首句=切档确认框原文，其后
                // 一句=对话记录留存口径 m10）。
                title: const Text('本地模型管理'),
                subtitle: Text(
                    '云端处理：照片压缩到长边 ${AppConfig.enrichUploadLongEdge} 后上传到云端做识别、分类和命名；'
                    '助手在云端档还会发送你的提问与历史、检索词、工具读到的 OCR 文字/文件名/日期/GPS/人物与分类名称，'
                    '以及你看过的照片缩略图。\n'
                    '本地处理：切换后照片仅在本地处理，云端功能将停用。'
                    '对话记录保存在本机应用目录，清空对话或删除会话后不再保留。'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await context.push('/settings/models');
                  if (mounted) {
                    // 模型管理页可能改过档位：token 变化令模式卡与聚合档位重读（#296 同因）。
                    setState(() => _modeRefreshToken++);
                  }
                },
              ),
            ],
          ),
          _Section(
            title: 'OCR 引擎',
            icon: Icons.cloud_outlined,
            children: [
              _OcrModeTile(key: ValueKey(_modeRefreshToken)),
            ],
          ),
          _Section(
            title: '相册整理',
            icon: Icons.auto_awesome_outlined,
            children: [
              Consumer(builder: (context, ref, _) {
                final evlm = ref.watch(eventVlmControllerProvider);
                final running = evlm.phase == EventVlmPhase.running;
                return ListTile(
                  leading: const Icon(Icons.label_important_outline),
                  title: const Text('VLM 智能重命名'),
                  subtitle: Text(eventVlmSubtitle(evlm)),
                  trailing: running
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : FilledButton.tonal(
                          onPressed: () {
                            ref
                                .read(eventVlmControllerProvider.notifier)
                                .renameAll();
                          },
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('开始'),
                        ),
                );
              }),
            ],
          ),
          _Section(
            title: '清理',
            icon: Icons.cleaning_services_outlined,
            children: [
              ListTile(
                leading: const Icon(Icons.content_copy),
                title: const Text('重复与相似照片'),
                subtitle: const Text('纯本地扫描 · 择优保留建议 · 手动确认'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => context.push('/settings/dedup'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('回收站'),
                subtitle: const Text('已清理照片 · 30 天内可恢复'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => context.push('/settings/trash'),
              ),
            ],
          ),
          _Section(
            title: '相册显示',
            icon: Icons.photo_library_outlined,
            children: [
              Consumer(builder: (context, ref, _) {
                final settings = ref.watch(albumMergeSettingsProvider);
                return SwitchListTile(
                  secondary: const Icon(Icons.collections_bookmark_outlined),
                  title: const Text('相似照片合并'),
                  subtitle: Text(settings.enabled
                      ? '连续相似照片折叠为一张，长按可展开查看全部'
                      : '关闭：所有照片平铺展示'),
                  value: settings.enabled,
                  onChanged: (v) => ref
                      .read(albumMergeSettingsProvider.notifier)
                      .setEnabled(v),
                );
              }),
              Consumer(builder: (context, ref, _) {
                final settings = ref.watch(albumMergeSettingsProvider);
                if (!settings.enabled) return const SizedBox.shrink();
                return ListTile(
                  leading: const Icon(Icons.tune_outlined),
                  title: const Text('合并灵敏度'),
                  subtitle: Text(settings.level == 's1'
                      ? '仅删除级（几乎完全相同）'
                      : '含连拍级（同场景重复）'),
                  trailing: SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 's1', label: Text('严格')),
                      ButtonSegment(value: 's2', label: Text('宽松')),
                    ],
                    selected: {settings.level},
                    onSelectionChanged: (s) => ref
                        .read(albumMergeSettingsProvider.notifier)
                        .setLevel(s.first),
                    showSelectedIcon: false,
                  ),
                );
              }),
              Consumer(builder: (context, ref, _) {
                final layout = ref.watch(albumLayoutProvider);
                return ListTile(
                  leading: const Icon(Icons.grid_view_outlined),
                  title: const Text('相册版式'),
                  subtitle: Text(layout.label),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    final chosen = await showDialog<AlbumLayout>(
                      context: context,
                      builder: (ctx) => SimpleDialog(
                        title: const Text('相册版式'),
                        children: [
                          RadioGroup<AlbumLayout>(
                            groupValue: layout,
                            onChanged: (v) {
                              if (v != null) Navigator.pop(ctx, v);
                            },
                            child: Column(
                              children: [
                                for (final opt in AlbumLayout.values)
                                  RadioListTile<AlbumLayout>(
                                    title: Text(opt.label),
                                    value: opt,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                    if (chosen != null) {
                      ref.read(albumLayoutProvider.notifier).set(chosen);
                    }
                  },
                );
              }),
              Consumer(builder: (context, ref, _) {
                final columns = ref.watch(waterfallColumnsProvider);
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(children: [
                        Icon(Icons.view_week_outlined),
                        SizedBox(width: 16),
                        Text('瀑布流列数'),
                      ]),
                      // 说明与标题左对齐：缩进 = 图标 24 + 间距 16（与标题行的前导宽度一致）。
                      Padding(
                        padding: const EdgeInsets.only(left: 24 + 16),
                        child: Text('$columns 列'),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<int>(
                          segments: const [
                            ButtonSegment(value: 2, label: Text('2列')),
                            ButtonSegment(value: 3, label: Text('3列')),
                            ButtonSegment(value: 4, label: Text('4列')),
                          ],
                          selected: {columns},
                          onSelectionChanged: (s) {
                            ref.read(waterfallColumnsProvider.notifier).set(s.first);
                          },
                          showSelectedIcon: false,
                        ),
                      ),
                    ],
                  ),
                );
              }),
              Consumer(builder: (context, ref, _) {
                final enabled = ref.watch(advancedGroupingProvider);
                return SwitchListTile(
                  secondary: const Icon(Icons.category_outlined),
                  title: const Text('高级分组'),
                  subtitle: Text(enabled
                      ? '相册页显示全部分组选项（按事件/网格/按目录/按类型）'
                      : '仅显示按事件和网格（默认）'),
                  value: enabled,
                  onChanged: (v) =>
                      ref.read(advancedGroupingProvider.notifier).set(v),
                );
              }),
            ],
          ),
          _Section(
            title: '开发者',
            icon: Icons.developer_mode,
            children: [
              Consumer(builder: (context, ref, _) {
                final st = ref.watch(albumSearchControllerProvider);
                if (!AppConfig.enableImageBudget) {
                  return const ListTile(
                    leading: Icon(Icons.savings_outlined),
                    title: Text('今日图片预算'),
                    subtitle: Text('已关闭（功能测试模式）'),
                  );
                }
                final left = st.budgetLimit - st.budgetUsed;
                return ListTile(
                  leading: const Icon(Icons.savings_outlined),
                  title: const Text('今日图片预算'),
                  subtitle: Text('余 $left / ${st.budgetLimit}（重排上云缩略图）'),
                );
              }),
              Consumer(builder: (context, ref, _) {
                final p = ref.watch(pipelineControllerProvider);
                final prog = ref.watch(pipelineStageProgressProvider);
                final running = p.phase == PipelinePhase.running;
                final zh = pipelineStageLabel(p.stage) ?? '整理';
                final label = switch (p.phase) {
                  PipelinePhase.idle => '空闲',
                  PipelinePhase.running => prog == null
                      ? '运行中：$zh'
                      : '运行中：$zh ${prog.$1}/${prog.$2}',
                  PipelinePhase.done => '上次完成',
                  PipelinePhase.error => pipelineStageLabel(p.stage) == null
                      ? '上次出错'
                      : '上次出错：${pipelineStageLabel(p.stage)}',
                };
                // S9：enrich 段用自己的起点与本轮 done 算速率（doneBase 是
                // 重启前完成的，与本轮速率无关）；剩余量仍取进度对的
                // (total-done) —— 那是全量口径，剩余工作也确实是全量的。
                final enrich = p.stage == 'enrich'
                    ? ref.watch(enrichControllerProvider)
                    : null;
                final eta = running
                    ? (enrich != null
                        ? _etaText(enrich.stageStartedAtMs, prog,
                            // 本段速率用本轮 done；剩余量用进度对的库内累计。
                            stageDone: enrich.done)
                        : _etaText(p.startedAt, prog))
                    : null;
                return ListTile(
                  leading: const Icon(Icons.account_tree_outlined),
                  title: const Text('增量管线'),
                  subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label),
                        // T6：段内计数 + 已用秒数（无计数段只显示耗时）。
                        if (running)
                          Consumer(builder: (context, ref, _) {
                            final sub = ref.watch(pipelineStageSubProgressProvider);
                            return sub == null
                                ? const SizedBox.shrink()
                                : Text(sub.toString(),
                                    style: Theme.of(context).textTheme.bodySmall);
                          }),
                        if (eta != null)
                          Text(eta,
                              style: Theme.of(context).textTheme.bodySmall),
                        if (running && prog != null && prog.$2 > 0) ...[
                          const SizedBox(height: 4),
                          LinearProgressIndicator(
                              value: prog.$1 / prog.$2, minHeight: 4),
                        ],
                      ]),
                );
              }),
              ListTile(
                leading: const Icon(Icons.copy_all_outlined),
                title: const Text('复制管线诊断'),
                subtitle: const Text('复制上轮阶段耗时、库计数、档位与最近错误'),
                onTap: () async {
                  try {
                    final text = await loadPipelineDiagnostics(ref);
                    await Clipboard.setData(ClipboardData(text: text));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('诊断信息已复制')));
                    }
                  } catch (_) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('复制失败，请重试')));
                    }
                  }
                },
              ),
              // T5：上轮管线被杀（OOM/滑杀/崩溃）留下的阶段断点——非
              // running 且有断点才显示，点「继续整理」重跑管线。
              Consumer(builder: (context, ref, _) {
                final p = ref.watch(pipelineControllerProvider);
                if (p.phase == PipelinePhase.running) {
                  return const SizedBox.shrink();
                }
                return ref.watch(pipelineCheckpointStageProvider).when(
                      data: (stage) {
                        if (stage == null || stage.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        final zh = pipelineStageLabel(stage) ?? '整理';
                        return ListTile(
                          leading: const Icon(Icons.play_circle_outline),
                          title: const Text('上次整理未完成'),
                          subtitle: Text('中断在：$zh'),
                          trailing: TextButton(
                            onPressed: () async {
                              var queued = false;
                              var ok = true;
                              try {
                                final outcome = await ref
                                    .read(pipelineControllerProvider.notifier)
                                    .requestManualRetry();
                                queued = outcome == ManualRetryOutcome.queued;
                                // 排队后由扫描终态自动执行，此刻不能清断点行。
                                ok = outcome == ManualRetryOutcome.ran;
                              } catch (_) {
                                // 续跑失败：相位已落 error，断点行保留再试。
                                ok = false;
                              }
                              // #127：失败不再无感——给一条反馈；成功才清断点行。
                              if (!context.mounted) return;
                              if (queued) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('扫描结束后将自动重试')));
                              } else if (ok) {
                                ref.invalidate(
                                    pipelineCheckpointStageProvider);
                              } else {
                                ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('继续整理失败，请稍后再试')));
                              }
                            },
                            child: const Text('继续整理'),
                          ),
                        );
                      },
                      loading: () => const SizedBox.shrink(),
                      error: (_, _) => const SizedBox.shrink(),
                    );
              }),
              // S2（2026-11-26）：原「关于」小节两行并入开发者末尾，空小节删除。
              ListTile(
                leading: const Icon(Icons.verified_outlined),
                title: const Text('P0 验证基线'),
                subtitle: const Text(
                    '检索 R@10 0.793 · 事件 F1 0.675 · 旅行 IoU 0.949'),
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('上游文档'),
                subtitle: const Text('企划书 / 功能实现细化 / P0 结论报告'),
              ),
            ],
          ),
          // S2（2026-11-26）：首屏先回答模式与整理——密钥是可选配置、OCR 性能
          // 是调优项，二者下沉到开发者小节之后。
          _Section(
            title: '使用自己的密钥（可选）',
            icon: Icons.key_outlined,
            children: [
              // 2026-09-17：Doubao Embedding Key 退役——视觉向量切自部署
              // WeMM FC（固定 token，无需用户填）。
              // 2026-10-08：rerank key 退役——v2 rerank 链移除，生产恒 v21。
              _KeyTile(
                icon: Icons.gavel_outlined,
                title: 'qwen-vl Judge Key',
                obscure: true,
                onSaved: (v) => ref
                    .read(albumSearchControllerProvider.notifier)
                    .setKeys(judgeKey: v),
              ),
            ],
          ),
          _Section(
            title: 'OCR 性能',
            icon: Icons.speed_outlined,
            children: [
              _OcrPerfTile(),
            ],
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.title,
    required this.icon,
    required this.children,
  });

  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Card(
        elevation: 0,
        color: scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.l),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.15),
            width: 0.5,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.1),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(icon, size: 14, color: scheme.primary),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ],
              ),
            ),
            ...children,
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}

/// 密钥输入行：点按弹对话框，保存到 SharedPreferences 并回调
/// 注入搜索控制器；长按清空。未自定义时副标题提示走开发档。
class _KeyTile extends StatefulWidget {
  const _KeyTile({
    required this.icon,
    required this.title,
    required this.onSaved,
    this.obscure = false,
  });

  final IconData icon;
  final String title;
  final void Function(String?) onSaved;
  final bool obscure;

  @override
  State<_KeyTile> createState() => _KeyTileState();
}

class _KeyTileState extends State<_KeyTile> {
  String _current = '';

  @override
  void initState() {
    super.initState();
    ApiKeysStore.load().then((m) {
      if (mounted) setState(() => _current = m['judge'] ?? '');
      // #411：读档失败按未配置处理——不让异步异常炸到未捕获区，
      // 瓦片保持可重试（重进页面重读）。
    }, onError: (_) {});
  }

  Future<void> _edit() async {
    final ctrl = TextEditingController(text: _current);
    ModalRoute<Object?>? dialogRoute;
    try {
      final saved = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          dialogRoute = ModalRoute.of(ctx);
          return AlertDialog(
            title: Text(widget.title),
            content: TextField(
              controller: ctrl,
              autofocus: true,
              obscureText: widget.obscure,
              // #86：密钥不进 IME 词库/自动填充——关掉纠错建议与自动填充通道。
              autocorrect: false,
              enableSuggestions: false,
              autofillHints: const <String>[],
              keyboardType: TextInputType.visiblePassword,
              onSubmitted: (_) => Navigator.pop(ctx, true), // 回车=保存
              decoration: const InputDecoration(
                hintText: '粘贴 key；留空保存 = 恢复开发档',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('保存'),
              ),
            ],
          );
        },
      );
      if (saved != true) return;
      final v = ctrl.text.trim();
      await ApiKeysStore.save(judge: v);
      widget.onSaved(v.isEmpty ? null : v);
      if (mounted) {
        setState(() => _current = v);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(v.isEmpty ? '已清除，回退开发档 key' : '已保存，使用时验证'),
        ));
      }
    } finally {
      // #86：取消/保存后都释放控制器，明文不滞留到 GC。弹层退出动画期间
      // TextField 仍在构建——等路由动画收尾（dismissed）再释放。
      final anim = dialogRoute?.animation;
      if (anim != null && anim.status != AnimationStatus.dismissed) {
        void onStatus(AnimationStatus st) {
          if (st == AnimationStatus.dismissed) {
            anim.removeStatusListener(onStatus);
            ctrl.dispose();
          }
        }

        anim.addStatusListener(onStatus);
      } else {
        ctrl.dispose();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final configured = _current.isNotEmpty;
    return ListTile(
      leading: Icon(widget.icon),
      title: Text(widget.title),
      subtitle: Text(configured
          ? '已自定义（点按修改 · 长按清除）'
          : '未配置 · 使用开发档 key（点按填写）'),
      trailing: configured
          ? const Icon(Icons.check_circle, color: AppColors.success)
          : const Icon(Icons.chevron_right),
      onTap: _edit,
      onLongPress: configured
          ? () async {
              final confirmed = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('清除密钥'),
                  content: const Text('将回退开发档 key，确认清除？'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('清除'),
                    ),
                  ],
                ),
              );
              if (confirmed != true) return;
              await ApiKeysStore.save(judge: '');
              widget.onSaved(null);
              if (mounted) setState(() => _current = '');
            }
          : null,
    );
  }
}

/// OCR 引擎模式（2026-09-11 在线/离线可选）：
/// offline = 本地 paddle（隐私、无网可用、自适应并发）；
/// online = AI Studio PP-OCRv6 云（质量略高，每日 2 万页免费额度；
/// 断网/超额度单张自动回落本地，不停摆）。
class _OcrModeTile extends StatefulWidget {
  const _OcrModeTile({super.key});

  @override
  State<_OcrModeTile> createState() => _OcrModeTileState();
}

class _OcrModeTileState extends State<_OcrModeTile> {
  OcrMode? _mode;

  @override
  void initState() {
    super.initState();
    OcrModeStore.loadOrNull().then((m) {
      if (mounted) setState(() => _mode = m);
    });
    // 通道死→null（瓦片禁用+「加载中」），不谎报档位；缺键=默认档照常显示。
  }

  @override
  Widget build(BuildContext context) {
    final online = _mode == OcrMode.online;
    return SwitchListTile(
      secondary: Icon(online ? Icons.cloud_done : Icons.cloud_off),
      title: const Text('在线 OCR（PP-OCRv6 云）'),
      // #275/#276：加载中不再渲染成本地档文案（假档位），如实显示加载态。
      subtitle: Text(_mode == null
          ? '模式加载中…'
          : online
              ? '质量略高 · 每日 2 万页免费 · 断网自动回落本地'
              : '本地 paddle · 隐私 · 无需联网'),
      value: online,
      onChanged: _mode == null
          ? null
          : (v) async {
              // #79：离线→在线是照片 OCR 内容出端的开关（与 enrich 两臂
              // 均上云不同），开启前给一次征询；关回本地不拦。
              if (v) {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('开启在线 OCR？'),
                    content: const Text(
                        '照片识别将上传云端处理（每日 2 万页免费额度，'
                        '断网/超额度单张自动回落本地）。确认开启？'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('开启'),
                      ),
                    ],
                  ),
                );
                if (ok != true) return;
              }
              final m = v ? OcrMode.online : OcrMode.offline;
              final ok = await OcrModeStore.save(m);
              // #315：await 间隙可能已离开页面。
              if (!mounted) return;
              if (!ok) {
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('设置未保存，请重试')));
                return; // 不 setState：开关弹回原档位，不谎报已保存。
              }
              setState(() => _mode = m);
            },
    );
  }
}

/// OCR 性能设置（2026-09-11 设备自适应）：显示当前并发档 + 手动档选择 +
/// 自动测优。档位含义：池实例数 × 每实例线程（2×2=4 核）。小核机 2 最优，
/// 大核旗舰可试 3-4（自动测优 30-60s 用真实照片测出）。
class _OcrPerfTile extends ConsumerStatefulWidget {
  @override
  ConsumerState<_OcrPerfTile> createState() => _OcrPerfTileState();
}

class _OcrPerfTileState extends ConsumerState<_OcrPerfTile> {
  int? _pool;
  bool _testing = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final saved = await OcrPerf.load();
    if (mounted) {
      setState(() {
        _pool = saved?.pool ?? 2;
        _status = saved == null ? '默认 2×2（未测优）' : '已配置 ${saved.pool}×${saved.threads}';
      });
    }
  }

  Future<void> _autoTune() async {
    if (_testing) return;
    setState(() => _testing = true);
    try {
      // 样本：app 自己的缩略图（取前 6 张已入库照片）。
      final db = await ref.read(appDatabaseProvider.future);
      final metas = db.photoMeta.listAll();
      final samples = <File>[
        for (final m in metas.take(6))
          if (m.thumbPath != null && File(m.thumbPath!).existsSync())
            File(m.thumbPath!),
      ];
      if (samples.isEmpty) {
        if (mounted) setState(() => _status = '无样本（先扫描照片）');
        return;
      }
      final r = await OcrPerf.autotune(samples);
      if (!mounted) return; // #315：await 间隙可能已离开页面
      setState(() {
        _pool = r.pool;
        _status = '测优完成：${r.pool}×2（${r.msPerImg.toStringAsFixed(0)}ms/张）';
      });
    } catch (_) {
      // #128：测优失败给如实状态行——此前 try/finally 无 catch，异常
      // 逃逸成未捕获异步错误且 UI 无任何失败反馈。
      if (mounted) setState(() => _status = '测优失败，请重试');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.tune),
          title: const Text('并发档位（实例×线程）'),
          subtitle: Text(_status),
          trailing: _testing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : PopupMenuButton<int>(
                  initialValue: _pool,
                  onSelected: (v) async {
                    await OcrPerf.saveManual(v, 2);
                    // #315：await 间隙可能已离开页面。
                    if (!mounted) return;
                    setState(() {
                      _pool = v;
                      _status = '手动档 $v×2（下次 OCR 生效）';
                    });
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 1, child: Text('1×2（省电）')),
                    PopupMenuItem(value: 2, child: Text('2×2（默认）')),
                    PopupMenuItem(value: 3, child: Text('3×2（大核机）')),
                    PopupMenuItem(value: 4, child: Text('4×2（旗舰）')),
                  ],
                ),
        ),
        ListTile(
          leading: const Icon(Icons.speed),
          title: const Text('自动测优'),
          subtitle: const Text('用 6 张照片实测各档吞吐（约 1 分钟）'),
          onTap: _testing ? null : _autoTune,
        ),
      ],
    );
  }
}

/// 线性 ETA（P4）：done>=20 才估，避免早期抖动；<90s 显示秒。
///
/// S9（对抗审查，2026-11-10）：rate 的输入必须同口径。[stageDone] 给本段
/// 自己的完成数（enrich 传本轮 done，不含 doneBase——那是重启前完成的，
/// 与本轮速率无关）；[startedAt] 也必须是同一段的起点。缺省时两者回退到
/// 管线级（其余三个阶段的 done 本就是本轮口径）。剩余量恒取进度对的差值。
String? _etaText(int? startedAt, (int, int)? prog, {int? stageDone}) {
  if (startedAt == null || prog == null) return null;
  final doneNow = stageDone ?? prog.$1;
  if (doneNow < 20) return null;
  final elapsed = DateTime.now().millisecondsSinceEpoch - startedAt;
  final msPerItem = elapsed / doneNow;
  // 剩余量取进度对的库内累计差（与进度条同一口径）；速率取本段分子。
  final remainMs = (prog.$2 - prog.$1) * msPerItem;
  if (remainMs <= 0) return null;
  if (remainMs < 90 * 1000) return '约剩 ${(remainMs / 1000).round()} 秒';
  return '约剩 ${(remainMs / 60000).ceil()} 分钟';
}
