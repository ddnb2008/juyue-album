/// share_photos（B3 U1）：agent 选图→分享确认卡，绝不直接发送。
/// 卡执行=调起系统分享面板，发送由用户完成（App 出网零新增）。
/// propose 型工具：零 TurnGuard（propose_cleanup 先例——出卡不落库）。
library;

import 'agent_tools.dart';
import 'tool_impl_organize.dart' show newProposalId;

/// 分享张数上限（A1：够一次社交分享、卡面可滚；schema 与运行时双口）。
const int kShareCap = 20;

/// photo_ids 数组护栏（organize _stringList 同款口径：FormatException
/// 由调用处 catch 转校验错误，非字符串元素显式报错不静默丢）。
List<String> _stringList(Object? raw, String field) {
  if (raw is! List) throw FormatException('$field 必须是字符串数组');
  return [
    for (final e in raw)
      e is String ? e : throw FormatException('$field 含非字符串元素'),
  ];
}

final List<AgentToolDef> sharePhotosTools = [
  AgentToolDef(
    'share_photos',
    '生成分享确认卡（不直接发送）。photo_ids 须来自检索/查询工具的结果。用户确认后调起系统分享面板，发送由用户完成。',
    {
      'type': 'object',
      'properties': {
        'photo_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': kShareCap,
        },
      },
      'required': ['photo_ids'],
    },
    sharePhotos,
    statusLabel: '选图分享',
    risk: ToolRisk.read,
  ),
];

Future<ToolOutcome> sharePhotos(Map<String, dynamic> a, ToolDeps deps) async {
  try {
    // 重复 id 会让卡面计数虚增（merge/propose 同款去重保序）。
    final ids = _stringList(a['photo_ids'], 'photo_ids').toSet().toList();
    if (ids.isEmpty) {
      return const ToolOutcome('校验错误：photo_ids 必填');
    }
    // schema maxItems 只是引导，模型可越——运行时口同 propose_cleanup 999 门。
    if (ids.length > kShareCap) {
      return ToolOutcome(
          '校验错误：单次分享张数过多（当前 ${ids.length}，上限 $kShareCap），请分批处理');
    }
    final known = deps.db.photoMeta.existingIds(ids); // A14② 点查替全表
    final missing = [for (final id in ids) if (!known.contains(id)) id];
    if (missing.isNotEmpty) {
      return ToolOutcome(
          '校验错误：以下 photo_id 不存在：${missing.join(', ')}（禁止编造 id）');
    }
    return ToolOutcome(
      '已生成分享确认卡：${ids.length} 张。\n'
      '等待用户在确认卡上确认（确认后调起系统分享面板，是否发送由用户在面板决定）。',
      shareProposal: ShareProposal(
          id: newProposalId('share'), photoIds: ids, mode: 'original'),
    );
  } on FormatException catch (e) {
    return ToolOutcome('校验错误：${e.message}');
  }
}
