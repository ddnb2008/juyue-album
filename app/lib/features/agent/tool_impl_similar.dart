/// 图搜图工具（T6，2026-11-14）：find_similar —— 以参照照片的
/// visual_vec（缺则回退 ocr_full_vec，回复注明）作 query 向量走
/// SearchService 向量入口（v21 同款打分），出相似图组。只读：无提案、
/// 无写路径，确认卡零涉入。
library;

import 'agent_tools.dart';
import 'tool_impl_query.dart' show fmtDate;
import 'tool_impl_search.dart' show cleanupActionHint, hasActiveIgnoreFingerprint;
import 'tool_impl_view.dart' show kShowCap;

/// 相似列表正文行数上限（candidateIds 带全量，正文截断注明）。
const int kSimilarListCap = 12;

final List<AgentToolDef> similarTools = [
  AgentToolDef(
    'find_similar',
    '图搜图：找与某张照片内容相似的照片。给参照照片的 photo_id，结果自动展示给用户。适合「找和这张差不多的」。',
    {
      'type': 'object',
      'properties': {
        'photo_id': {'type': 'string', 'description': '参照照片 id；省略时用会话内最近展示/刚打开的照片'},
      },
      // 不强制 photo_id：有隐式参照（详情页进入 or 刚展示 ImagesRow + 「这张」）
      // 时工具层兜底取 deps.implicitPhotoId；无参照仍走原有校验错误。
      'required': [],
    },
    findSimilar,
    statusLabel: '找相似',
    risk: ToolRisk.read,
  ),
];

Future<ToolOutcome> findSimilar(Map<String, dynamic> a, ToolDeps deps) async {
  final rawPid = a['photo_id'];
  final pid = resolvePhotoIdArg(rawPid, deps.implicitPhotoId);
  if (pid.isEmpty) {
    return ToolOutcome(
        photoIdArgHasReferenceMarker(rawPid)
            ? '校验错误：本轮没有参照照片，请先用 query_photos 找到照片再传 photo_id'
            : '校验错误：photo_id 不能为空',
        candidateIds: []);
  }
  final m = deps.db.photoMeta.findById(pid);
  if (m == null || m.deleted) {
    // pid 已归一；带标记的参数在空参照时上面提前返回，此处必为无标记 id。
    return ToolOutcome('校验错误：照片 $pid 不存在（禁止编造 id）', candidateIds: []);
  }

  // 参照向量：visual_vec 优先；缺则回退 ocr_full_vec（文本空间，回复注明）。
  var qv = deps.db.visualVec.get(pid);
  var space = 'visual';
  var via = '视觉向量';
  if (qv == null) {
    qv = deps.db.ocrFullVec.load(pid);
    space = 'text';
    via = 'OCR 文字向量（该照片缺视觉向量）';
  }
  if (qv == null) {
    return ToolOutcome('这张照片还没有特征向量（未完成管线处理），暂时找不了相似。',
        candidateIds: []);
  }

  final r = await deps.search.searchByVector(qv, space: space);
  // 排除参照图自身（自身 cos=1 恒榜首；组展开也可能带出自身成员）。
  final items = [for (final it in r.items) if (it.photoId != pid) it];
  if (items.isEmpty) {
    return const ToolOutcome(
        '没有找到与这张相似的照片（已排除参照图自身；当前没有达到相似度门槛的照片）',
        candidateIds: []);
  }

  final buf = StringBuffer(
      '相似照片 ${items.length} 张（$via）（本次已展示 ${items.length < kShowCap ? items.length : kShowCap} 张）\n');
  for (final it in items.take(kSimilarListCap)) {
    final mm = deps.db.photoMeta.findById(it.photoId);
    buf.writeln('${it.photoId} | ${fmtDate(mm?.exifTime)} | '
        '相似度 ${it.score.toStringAsFixed(2)}');
  }
  if (items.length > kSimilarListCap) {
    buf.write('（显示前 $kSimilarListCap，共 ${items.length}）');
  }

  final allIds = items.map((it) => it.photoId).toList();
  // T4：相似结果含去重组组员时按真实组数出清理提示；组数=折叠去重组的
  // 根代表数（同组多成员同分展开仍只算一组），无组/已忽略指纹不出。
  final skipMap = deps.db.dedupMerge.loadSkipMap();
  final groupCount = {
    for (final it in items)
      if (it.source == 'group') skipMap[it.photoId] ?? it.photoId,
  }.length;
  if (groupCount > 0 && !hasActiveIgnoreFingerprint(deps.db)) {
    buf.write('\n\n${cleanupActionHint(groupCount)}');
  }
  // F4: candidate set = full result (uncapped); caps are display-only
  return ToolOutcome(buf.toString(),
      showPhotoIds: allIds.take(kShowCap).toList(),
      candidateIds: allIds,
      candidateHitCount: allIds.length);
}
