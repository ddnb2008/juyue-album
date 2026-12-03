/// 事件/回忆工具（2026-11-14）：list_events / list_memories。均只读，
/// 不进任何写路径。
library;

import '../album/memories.dart';
import '../../core/config/app_config.dart' show AppConfig;
import 'agent_tools.dart';

/// 起止日期只到天（fmtDate 的 HH:mm 对事件跨度是噪音）。
String _fmtDay(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';
}

/// nameSrc 中文标签（与 EventDao 注释同源：'vlm'=V7 看图命名，
/// 'fallback'=三级兜底命名）。
String _nameSrcLabel(String src) => src == 'vlm' ? '看图命名' : '兜底命名';

Future<ToolOutcome> _listEvents(
    Map<String, dynamic> a, ToolDeps deps) async {
  final events = deps.db.eventDao.listEvents();
  final travels = deps.db.eventDao.listTravels();
  if (events.isEmpty && travels.isEmpty) {
    return const ToolOutcome(
        '还没有达到聚合门槛的事件：每天至少 ${AppConfig.eventMinDayPhotos} 张照片'
        '才会形成事件；先到相册页扫描入库或继续积累照片。');
  }
  final lines = [
    if (events.isNotEmpty) ...[
      '共 ${events.length} 个事件：',
      for (final e in events)
        '${e.eventKey} | ${sanitizeName(e.name ?? '未命名')} | ${e.n} 张 | '
            '${_fmtDay(e.startMs)} ~ ${_fmtDay(e.endMs)} | '
            '${_nameSrcLabel(e.nameSrc)}',
    ],
    if (travels.isNotEmpty) ...[
      '共 ${travels.length} 次旅行：',
      for (final t in travels)
        '${t.travelId} | ${sanitizeName(t.name)} | ${t.n} 张 | '
            '${_fmtDay(t.startMs)} ~ ${_fmtDay(t.endMs)}',
    ],
  ];
  return ToolOutcome(lines.join('\n'));
}

Future<ToolOutcome> _listMemories(
    Map<String, dynamic> a, ToolDeps deps) async {
  // 与 memoriesProvider 同一纯函数、同一取数口径（listAll）——工具与
  // 相册页「今日回忆」条同批数据。
  final groups = memoriesOf(deps.db.photoMeta.listAll(), now: DateTime.now());
  if (groups.isEmpty) {
    return const ToolOutcome(
        '暂无「今日回忆」：最近三年还没有同一天的照片；至少一年前的同日照片才会形成回忆。');
  }
  // 抽样缩略图给用户看（同 UI 条每卡 3 张惯例），文字只报组与张数。
  final show = [
    for (final g in groups) ...g.photos.take(3).map((m) => m.id),
  ];
  return ToolOutcome(
    '今日回忆：\n'
    '${[
      for (final g in groups)
        '${g.yearsAgo} 年前的今天 · ${g.photos.length} 张'
            '${g.usedNearbyFallback ? '（$kMemoriesFallbackLine）' : ''}',
    ].join('\n')}',
    showPhotoIds: show,
  );
}

final List<AgentToolDef> eventAndMemoryTools = [
  AgentToolDef(
    'list_events',
    '列出相册识别出的事件与旅行，每行=编号 | 名称 | 张数 | 起止日期 | 命名来源。回答「我上次旅行去了哪」「有哪些事件」时用。',
    {'type': 'object', 'properties': {}},
    _listEvents,
    statusLabel: '查看事件',
    risk: ToolRisk.read,
  ),
  AgentToolDef(
    'list_memories',
    '列出「今日回忆」：过去三年里每年今天的照片分组（附抽样缩略图）。用户问「N 年前的今天」「去年今天拍了什么」时用。',
    {'type': 'object', 'properties': {}},
    _listMemories,
    statusLabel: '查看今日回忆',
    risk: ToolRisk.read,
  ),
];
