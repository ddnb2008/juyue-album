/// suggest_action（scanbar-ux T10）：模型有后续动作建议时调用，建议以
/// 回复末尾小字行展示（assistant_page 渲染），不写进正文。
/// P12 主修转向（2026-11-15 用户改令）：守则8(d) 散文禁令降级为引流守卫
/// ——结构化小字是建议的唯一通道。纯建议型工具：不执行任何写操作、
/// 不落库、不出卡（propose_cleanup 先例——出结果不落库零 TurnGuard）。
library;

import 'agent_tools.dart';

/// 建议类型（起步只做建册合并一类；扩展时 enum 加值+渲染分支同步）。
const String kSuggestMergeIntoAlbum = 'merge_into_album';

/// photo_ids 数组上限（schema 与运行时双口，kShareCap 同款口径：
/// 建议行是小字，引用张数失控=行不可读+blob 膨胀）。
const int kSuggestPhotoCap = 20;

/// photo_ids 数组护栏（tool_share _stringList 同款口径：FormatException
/// 由调用处 catch 转校验错误，非字符串元素显式报错不静默丢）。
List<String> _stringList(Object? raw, String field) {
  if (raw is! List) throw FormatException('$field 必须是字符串数组');
  return [
    for (final e in raw)
      e is String ? e : throw FormatException('$field 含非字符串元素'),
  ];
}

final List<AgentToolDef> suggestActionTools = [
  AgentToolDef(
    'suggest_action',
    '向用户提出后续操作建议（展示在回复末尾小字，不在正文重复）。只对'
    '本轮对话里已展示给用户的照片提建议；没有建议就不调用，不要为调用而调用。',
    {
      'type': 'object',
      'properties': {
        'type': {
          'type': 'string',
          'enum': [kSuggestMergeIntoAlbum],
          'description': '建议类型，目前只支持 merge_into_album（合并成相册）',
        },
        'album_name': {
          'type': 'string',
          'description': '建议的相册名',
        },
        'photo_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': kSuggestPhotoCap,
          'description': '建议合并的照片 id（须来自本轮已展示的照片）',
        },
        'reason': {
          'type': 'string',
          'description': '一句话理由（短句）',
        },
      },
      'required': ['type', 'album_name', 'photo_ids', 'reason'],
    },
    suggestAction,
    statusLabel: '整理建议',
    risk: ToolRisk.read,
  ),
];

Future<ToolOutcome> suggestAction(Map<String, dynamic> a, ToolDeps deps) async {
  try {
    final type = a['type'];
    if (type is! String || type.isEmpty) {
      return const ToolOutcome('校验错误：type 必填');
    }
    if (type != kSuggestMergeIntoAlbum) {
      return ToolOutcome('校验错误：type 暂只支持 $kSuggestMergeIntoAlbum');
    }
    final albumName = a['album_name'];
    if (albumName is! String || albumName.trim().isEmpty) {
      return const ToolOutcome('校验错误：album_name 必填');
    }
    final reason = a['reason'];
    if (reason is! String || reason.trim().isEmpty) {
      return const ToolOutcome('校验错误：reason 必填');
    }
    final ids = _stringList(a['photo_ids'], 'photo_ids').toSet().toList();
    if (ids.isEmpty) {
      return const ToolOutcome('校验错误：photo_ids 必填');
    }
    // schema maxItems 只是引导，模型可越——运行时口同 share_photos 上限门。
    if (ids.length > kSuggestPhotoCap) {
      return ToolOutcome(
          '校验错误：建议引用照片过多（当前 ${ids.length}，上限 $kSuggestPhotoCap），请只引用本轮已展示的部分');
    }
    return ToolOutcome(
      '已生成建议行（仅展示；点建议行会注入一次性事实，由 organize 完成建册）：'
      '相册「${albumName.trim()}」，共 ${ids.length} 张照片，最多展示 2 条。',
      suggestAction: SuggestAction(
          albumName: albumName.trim(), photoIds: ids, reason: reason.trim()),
    );
  } on FormatException catch (e) {
    return ToolOutcome('校验错误：${e.message}');
  }
}
