/// 检索与重复组工具：search_photos（v21 链适配）+ find_duplicates
/// （dedup 三档 + 连拍带，spec §1 口径）。
library;

import 'dart:typed_data';

import '../../core/config/app_config.dart' show AppConfig;
import '../../core/db/app_database.dart' show AppDatabase;
import '../../domain/photo_meta.dart';
import '../dedup/dedup_service.dart' show dedupScan, groupByPairs;
import '../local_mode/active_mode.dart';
import '../search/search_service.dart' show SearchService, SearchResult;
import '../search/time_query.dart' show TimeWindow, inAnyWindow, parseTimeQuery;
import '../../core/utils/math_ext.dart';
import 'agent_tools.dart';
import 'agent_tuning.dart';
import 'tool_impl_query.dart'
    show
        appendDocInlineOcr,
        clusterNamesMap,
        fmtDate,
        kToolResultCap,
        paramWindowEchoLine,
        parseDate,
        zeroHitNotice;
import 'tool_impl_view.dart' show kShowCap;

/// v3/v21 检索链唯一 agent 侧包装（链文件零改动，spec §9-3）。
class V21SearchAdapter implements PhotoSearch {
  const V21SearchAdapter(this._s);
  final SearchService _s;
  @override
  @override
  Future<SearchResult> search(String query,
          {String? seatMode, List<TimeWindow>? extraTimeWindows}) =>
      _s.search(query, seatMode: seatMode, extraTimeWindows: extraTimeWindows);
  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) =>
      _s.searchByVector(qv, space: space);
}

/// 同日未命中文档自动附内联补充的上限（模型无需二跳）。
const int kSameDaySupplementCap = 6;

/// B1-6：查重结果快照句。stale（成员关系变化）/ingesting（还在入库）时
/// 前置，行动提示照旧保留，任何状态都不返回空串。
const String kDedupSnapshotLine = '正在入库/识别，查重结果是当前快照，可能变化';

/// T4：重复/相似组结果尾部的清理行动提示（工具结果注入，非软 prompt）。
/// 仅在组数 >0 且当前无有效 7 天忽略指纹时追加，N 用真实组数。
String cleanupActionHint(int groupCount, {bool stale = false, bool ingesting = false}) {
  final prefix = stale || ingesting ? '$kDedupSnapshotLine；' : '';
  return '$prefix发现 $groupCount 组重复；如用户意图涉及清理，可直接调用 propose_cleanup 出确认卡征询';
}

/// 7 天内存在任一 ignored:* 指纹时不再提示（抑制交给既有记忆层，
/// 工具层只读判定，零新通道）；显式清理诉求的豁免沿用既有记忆注入行。
/// 工具层无用户诉求信号，刻意不为此加新通道——被抑制的轮次仍由
/// _buildIgnoredMemoryLine 的「用户主动要求清理时不受此限制」兜底。
bool hasActiveIgnoreFingerprint(AppDatabase db) {
  final since = DateTime.now().millisecondsSinceEpoch - 7 * 24 * 3600 * 1000;
  return db.agentMemory.listSince(since).any((e) => e.$1.startsWith('ignored:'));
}

/// S1-F3：簇规模是跨日期全量，不能当成当前检索窗内的计数。
const String kClusterSizeQualifier = '此数=该簇跨全部日期的存活成员总数，非本窗口命中数';

/// 按档位返回 search_photos 工具定义（本地档描述含「本地语义检索」）。
List<AgentToolDef> searchAndDupToolsForMode(ActiveMode mode) {
  // B3-9：本地档忽略 seat 分座——把「未生效」写进模型看到的 schema 描述。
  final seatDesc = mode == ActiveMode.local
      ? '本地档忽略此参数（仅云端档按域偏好分座）'
      : '检索域偏好。auto=默认（判官分定座，不传即它）；text=全座位偏文字域（找截图/单据/记录，20/4）；visual=全座位偏视觉域（找实拍实物，4/20）；balanced=两面都要（12/12）。保底 4 席给非选中泳道防漏。';
  final searchDesc = mode == ActiveMode.local
      ? '本地语义检索照片（纯端侧 cos 匹配，无判官/意图打分）。适合「找有海的图」类模糊意图。按文件名找图请改用 query_photos 的 file_name 参数（本工具不支持文件名匹配）。'
      : '自然语言语义检索照片（含 OCR 语义），底层是相册主检索链。适合「找有海的图」类模糊意图。按文件名找图请改用 query_photos 的 file_name 参数（本工具不支持文件名匹配）。';

  return [
    AgentToolDef(
      'search_photos',
      searchDesc,
      {
        'type': 'object',
        'properties': {
          'query': {'type': 'string', 'description': '检索词。用内容名词描述要找的东西（如「英语单词」「合同」），勿用任务词（如「做翻译题」）——任务词会漏掉目标内容'},
          'limit': {'type': 'integer', 'description': '默认 20，上限 20'},
          'time_start': {
            'type': 'string',
            'description':
                '起始日 YYYY-MM-DD（含），设备本地时区。无拍摄时间的照片不参与时间过滤；用户说「最近」未指明天数时按最近 30 天取窗',
          },
          'time_end': {
            'type': 'string',
            'description': '结束日 YYYY-MM-DD（含当天）',
          },
          'mode': {
            'type': 'string',
            'enum': ['auto', 'text', 'visual', 'balanced'],
            'description': seatDesc,
          },
        },
        'required': ['query'],
      },
      (args, deps) => searchPhotos(args, deps, mode: mode),
      statusLabel: '检索',
    risk: ToolRisk.read,
    ),
    AgentToolDef(
      'find_duplicates',
      '按口径找重复/相似组。scope：same_image/pixel/semantic/burst。mode：detail(默认，返回每组成员)/summary(组摘要，每组展示代表)。清理大量重复时优先 summary。',
      {
        'type': 'object',
        'properties': {
          'scope': {
            'type': 'string',
            'enum': ['same_image', 'pixel', 'semantic', 'burst'],
          },
          'mode': {
            'type': 'string',
            'enum': ['detail', 'summary'],
            'description': 'detail=默认；summary=组摘要，展示每组代表',
          },
          'photo_id': {
            'type': 'string',
            'description': '可选：只看含这张照片的重复组；省略时用会话内最近展示/刚打开的照片',
          },
        },
        'required': ['scope'],
      },
      findDuplicates,
      statusLabel: '找重复',
      timeout: AgentTuning.dedupToolTimeout,
    risk: ToolRisk.read,
    ),
  ];
}

Future<ToolOutcome> searchPhotos(Map<String, dynamic> a, ToolDeps deps,
    {ActiveMode? mode}) async {
  // B3-9：本地档的检索域偏好不生效——回执明说，不悄悄吞参数。
  final localModeIgnored = mode == ActiveMode.local && a.containsKey('mode');
  final effectiveNote = localModeIgnored ? '（本地档：mode 未生效）' : '';
  final q = (a['query'] as String?) ?? '';
  if (q.trim().isEmpty) {
    return const ToolOutcome('校验错误：query 不能为空');
  }
  final limit = ((a['limit'] as num?)?.toInt() ?? 20).clamp(1, 20);
  final seatMode = a['mode'] as String?;

  // A5（2026-11-15）：schema 时间窗。日期契约与 query_photos 整份同款
  // （parseDate 畸形拦截 + te+1 天含当天 + #71 丢弃参数回显）。
  final rawTs = a['time_start'] as String?;
  final rawTe = a['time_end'] as String?;
  DateTime? ts = parseDate(rawTs);
  DateTime? te = parseDate(rawTe);
  if (te != null) te = te.add(const Duration(days: 1)); // 含当天
  final droppedDates = <String>[
    if (rawTs != null && ts == null) 'time_start',
    if (rawTe != null && te == null) 'time_end',
  ];

  // B1-2：库空快退只放 agent 工具层，SearchService.search() 公共语义零改动，
  // 不伪装成 degraded=true（预算降级另有契约）。
  final zeroNotice = zeroHitNotice(deps);
  if (deps.libraryState?.readiness == LibraryReadiness.empty ||
      (deps.libraryState == null && deps.db.photoMeta.count() == 0)) {
    final notes = StringBuffer();
    if (droppedDates.isNotEmpty) {
      notes.writeln(
          '注意：日期参数 ${droppedDates.join('、')} 无法识别，本次未按该参数过滤。');
    }
    final echo = paramWindowEchoLine(ts, te);
    if (echo != null) notes.writeln(echo);
    return ToolOutcome('$effectiveNote$notes$zeroNotice',
        candidateIds: [], dateFilterDropped: droppedDates.isNotEmpty);
  }

  // 单边开区间用宽哨兵补全（只给 start=检索该日之后全部；只给 end=之前全部）。
  final schemaWindows = ts == null && te == null
      ? null
      : [TimeWindow(ts ?? DateTime(2000, 1, 1), te ?? DateTime(2100, 12, 31), '指定时间窗')];

  // 双通道钉死：文本时间词预跑 parseTimeQuery（与 SearchService 内部
  // 同源解析）。文本窗与参数窗并存时回验证行（决策点在场），模型可
  // 发现口径冲突——静默并集不回话=驳回形态。
  List<TimeWindow>? textWindows;
  try {
    final travels = deps.db.eventDao.listTravels();
    final tw = parseTimeQuery(q, travelWindows: [
      for (final t in travels)
        TimeWindow(
            DateTime.fromMillisecondsSinceEpoch(t.startMs),
            DateTime.fromMillisecondsSinceEpoch(t.endMs),
            '旅行:${t.name}'),
    ]);
    textWindows = tw.windows;
  } on FormatException {
    textWindows = null; // 真实调用仍会在 SearchService 内抛同一错误
  }

  final r = await deps.search.search(q,
      seatMode: seatMode, extraTimeWindows: schemaWindows);

  // P7：轮内快照（升序 = 原 listAll 顺序，同日补充取法不变）。
  final metas = {for (final m in deps.photoMetas()) m.id: m};

  // 防御：search() 已在出口收口（P8 起本地档同样过 postProcessV21），
  // 此处按 exifTime 的参数窗补滤 provable no-op，仅作兜底保留。
  var items = r.items;
  var toolDropped = 0;
  if (schemaWindows != null) {
    final allWin = [...?textWindows, ...schemaWindows];
    final before = items.length;
    items = [
      for (final it in items)
        if (inAnyWindow(metas[it.photoId]?.exifTime, allWin)) it,
    ];
    toolDropped = before - items.length;
  }
  final outWin = r.windowDropped + toolDropped;

  // 判官 fail-open 降级：结果未经逐项核实（改写器已删除，不再有改写披露行）。
  final judgeDegradedNote = r.verdict == 'degraded' || r.cause == 'judge_fail'
      ? '本次检索结果未经逐项核实\n'
      : '';

  // 注意行前置（#71 同款：提示放在结果行之前）。双通道验证行在空窗态
  // 尤其必要——恰是模型需要发现口径冲突放宽重试的时刻。
  // P8：本地档结果如实说明（最相似前 24 张、无相似度下限、未经核实）；
  // 空结果（含 runner 不可用）不加说明行，回执与原来相同。
  final localNote = r.mode == 'local' && r.items.isNotEmpty
      ? '本地档：以下是设备上算出的最相似 24 张，没有相似度下限，也没有逐张核实。\n'
      : '';
  final notes = StringBuffer('$localNote$judgeDegradedNote');
  if (droppedDates.isNotEmpty) {
    notes.writeln(
        '注意：日期参数 ${droppedDates.join('、')} 无法识别，本次未按该参数过滤。');
  }
  // T4：参数时间窗回显（仅当有参数窗但无文本窗时）。双窗并存时下面的
  // 验证行已含参数窗描述，不重复。
  final echoLine = paramWindowEchoLine(ts, te);
  if (echoLine != null && textWindows == null) {
    notes.writeln(echoLine);
  }
  if (schemaWindows != null && textWindows != null) {
    final textDesc = textWindows.map(_winDesc).join('、');
    final schemaDesc = schemaWindows.map(_winDesc).join('、');
    notes.writeln('注意：查询文本时间词与 time_start/time_end 同时生效'
        '（任一窗口命中即保留，两窗并集）：文本窗=$textDesc；参数窗=$schemaDesc。'
        '若两者口径不符请核对后再筛选。');
  }

  // 空态文案（no_result verdict 或任何空命中）：空候选集显式清空，
  // 避免 loop 继续沿用上一条查询留下的候选进度。带窗时空态必须带上
  // 窗外候选数——模型据此放宽时间范围或去参数重试。
  if (r.verdict == 'no_result' || items.isEmpty) {
    final notice = zeroNotice.isNotEmpty ? '$zeroNotice\n' : '';
    if (schemaWindows != null) {
      // 窗滤零丢弃时不把未命中归因时间窗（复审 MINOR-2）：此时放宽窗宽
      // 是被误导的自纠，换检索词/去参数才有效。
      final msg = outWin > 0
          ? '时间窗内未找到相关照片（窗外 $outWin 张候选）。'
              '可放宽时间范围重试，或去掉 time_start/time_end 检索全库'
          : '未找到相关照片（时间窗未过滤任何候选，未命中与时间窗无关）。'
              '可去掉 time_start/time_end 检索全库，或换检索词重试';
      return ToolOutcome('$effectiveNote$notes$notice$msg',
          candidateIds: [], dateFilterDropped: droppedDates.isNotEmpty);
    }
    return ToolOutcome('$effectiveNote$notes$notice''未找到相关照片',
        candidateIds: [], dateFilterDropped: droppedDates.isNotEmpty);
  }

  final buf = StringBuffer('$effectiveNote$notes');
  buf.writeln(schemaWindows != null
      ? '检索「$q」时间窗内命中 ${items.length} 张（窗外 $outWin 张候选）'
          '（tier=${r.tier}${r.degraded ? '，降级模式' : ''}）'
      : '检索「$q」命中 ${r.items.length} 张'
          '（tier=${r.tier}${r.degraded ? '，降级模式' : ''}）');
  final clusterOf = deps.db.clusterDao.loadMembership();
  final clusterNames = clusterNamesMap(deps);
  final clusterSizes = <String, int>{};
  for (final cid in clusterOf.values) {
    clusterSizes[cid] = (clusterSizes[cid] ?? 0) + 1;
  }

  final displayed = <PhotoMeta>[];
  for (final it in items.take(limit)) {
    final m = metas[it.photoId];
    final cid = m == null ? null : clusterOf[m.id];
    final segment = cid == null
        ? ' | 散图'
        : ' | ${clusterNames[cid] ?? '未命名簇'}($cid)'
            '${clusterSizes[cid]! >= 2 ? '·${clusterSizes[cid]}张·$kClusterSizeQualifier' : ''}';
    buf.writeln('${it.photoId} | ${fmtDate(m?.exifTime)} | ${it.source} | '
        '${it.score.toStringAsFixed(2)}$segment');
    if (m != null) displayed.add(m);
  }
  // 计数行单真源：带窗时头部已报窗内总数，尾部只报截断；无窗时维持原口径。
  if (items.length > limit) {
    buf.write(schemaWindows != null
        ? '（显示前 $limit）'
        : '（显示前 $limit，共 ${r.items.length}）');
  }

  // 与 query_photos 同源：展示行内文档候选的 OCR 直接内联，防模型跳过全文。
  // 主结果先走既有内联段；同日补充作为第二段独立附加，两段各用
  // appendDocInlineOcr 原预算，零额外模型调用、零治理字段污染。
  var resultText = appendDocInlineOcr(buf.toString(), displayed, deps);

  // 决策点披露同日未命中文档：只按日历日聚合（无时间的行两侧皆排除）。
  final docRows = [
    for (final m in displayed)
      if (_isDoc(m) && m.exifTime != null) m,
  ];
  if (docRows.isNotEmpty) {
    // 扣除全集命中（含被 display 窗口截断的行）：截断未显示 ≠ 未命中。
    final matchedIds = items.map((it) => it.photoId).toSet();
    final unrecalled = <PhotoMeta>[];
    for (final m in metas.values) {
      if (!_isDoc(m) || m.exifTime == null || matchedIds.contains(m.id)) continue;
      if (docRows.any((d) => _dayKey(d.exifTime!) == _dayKey(m.exifTime!))) {
        unrecalled.add(m);
      }
    }
    if (unrecalled.isNotEmpty) {
      // 与已展示同日文档最近者优先，稳定排序（同距保持库序）。
      final ranked = <(PhotoMeta, int)>[
        for (var i = 0; i < unrecalled.length; i++) (unrecalled[i], i),
      ];
      ranked.sort((a, b) {
        final da = docRows
            .map((d) => _timeDistance(d, a.$1))
            .fold<int>(1 << 62, (cur, v) => v < cur ? v : cur);
        final db = docRows
            .map((d) => _timeDistance(d, b.$1))
            .fold<int>(1 << 62, (cur, v) => v < cur ? v : cur);
        final cmp = da.compareTo(db);
        return cmp != 0 ? cmp : a.$2.compareTo(b.$2);
      });
      final ordered = ranked.map((e) => e.$1).toList();
      final selected = ordered.take(kSameDaySupplementCap).toList();
      // S2-F6：同日补充是主命中表之外的材料，段首披露实际注入张数。
      final section = StringBuffer(
          '\n同日补充：以下 ${selected.length} 张同日文档未入本次检索命中——附内容供判断'
          '\n本次附上同日补充 ${selected.length} 张（列在下方），未计入上表，'
          '仅供背景，不得当作本次命中引用。');
      final inline = <PhotoMeta>[];
      for (final m in selected) {
        final cid = clusterOf[m.id];
        final segment = cid == null
            ? ' | 散图'
            : ' | ${clusterNames[cid] ?? '未命名簇'}($cid)'
                '${clusterSizes[cid]! >= 2 ? '·${clusterSizes[cid]}张·$kClusterSizeQualifier' : ''}';
        section.writeln();
        section.write('${m.id} | ${fmtDate(m.exifTime)} | '
            '${m.modality == MediaModality.document ? 'document' : 'doc'} | '
            '${m.carrier?.toLowerCase() == 'doc' ? 'doc（补充命中）' : 'query（补充命中）'}$segment');
        inline.add(m);
      }
      final withOcr = appendDocInlineOcr(section.toString(), inline, deps);
      final overflow = ordered.length - selected.length;
      if (overflow > 0) {
        section.clear();
        section.write(withOcr);
        section.writeln('\n另有 $overflow 张同日文档未在本次命中——需要完整覆盖时'
            '可用 query_photos 的 domain=document 加时间窗枚举');
      }
      resultText = '$resultText\n'
          '${overflow > 0 ? section.toString() : withOcr}';
    }
  }

  // T6：填 showPhotoIds(≤9) + candidateIds(全量)
  final allIds = items.map((it) => it.photoId).toList();
  final showIds = allIds.take(kShowCap).toList();
  return ToolOutcome(resultText,
      showPhotoIds: showIds,
      candidateIds: allIds,
      candidateHitCount: r.items.length,
      candidateCapped: items.length < r.items.length,
      dateFilterDropped: droppedDates.isNotEmpty);
}

bool _isDoc(PhotoMeta m) =>
    m.modality == MediaModality.document || m.carrier?.toLowerCase() == 'doc';

int _timeDistance(PhotoMeta d, PhotoMeta m) {
  final t = m.exifTime;
  if (t == null) return 1 << 62;
  return (d.exifTime!.difference(t)).inMicroseconds.abs();
}

String _dayKey(DateTime t) =>
    '${t.year}-${t.month.toString().padLeft(2, '0')}-'
    '${t.day.toString().padLeft(2, '0')}';

String _winDesc(TimeWindow w) =>
    '${sanitizeName(w.label)} ${_ymd(w.start)}~${_ymd(w.end)}';

String _ymd(DateTime t) =>
    '${t.year}-${t.month.toString().padLeft(2, '0')}-'
    '${t.day.toString().padLeft(2, '0')}';

Future<ToolOutcome> findDuplicates(Map<String, dynamic> a, ToolDeps deps) async {
  final scope = a['scope'] as String?;
  final mode = (a['mode'] as String?) ?? 'detail'; // 默认 detail
  // 显式 photo_id 优先；缺参或模型把参照标记整串抄进 photo_id 时，
  // 用会话隐式参照（仅由「这张/详情页」派生）。filterGroups 只在有参照时
  // 收窄到含该图的组；无参照恒等，行为逐字节不变。
  final rawPid = a['photo_id'];
  final resolved = resolvePhotoIdArg(rawPid, deps.implicitPhotoId);
  if (resolved.isEmpty && photoIdArgHasReferenceMarker(rawPid)) {
    return ToolOutcome(
        '校验错误：本轮没有参照照片，请先用 query_photos 找到照片再传 photo_id',
        candidateIds: []);
  }
  // null=无参照，filterGroups 恒等；空串（显式空参且无隐式）同旧行为不收窄。
  final refId = resolved.isEmpty ? null : resolved;
  List<List<String>> filterGroups(List<List<String>> groups) => refId == null
      ? groups
      : groups.where((g) => g.contains(refId)).toList();
  const scopes = ['same_image', 'pixel', 'semantic', 'burst'];
  if (scope == null || !scopes.contains(scope)) {
    return ToolOutcome('校验错误：scope 必须是 ${scopes.join('/')} 之一');
  }
  // B1-2：库空/在跑不跑四分支，直接统一文案（库空与在跑都不足以判定重复）。
  final dupNotice = zeroHitNotice(deps);
  if (dupNotice.isNotEmpty) {
    return ToolOutcome('$dupNotice 无法据此判断是否重复。', candidateIds: []);
  }
  switch (scope) {
    case 'same_image':
      final bySha = <String, List<PhotoMeta>>{};
      for (final m in deps.db.photoMeta.listAll()) {
        bySha.putIfAbsent(m.sha256, () => []).add(m);
      }
      final allGroups = [
        for (final g in bySha.values.where((g) => g.length > 1))
          g.map((m) => m.id).toList(),
      ];
      final groupIds = filterGroups(allGroups).take(kToolResultCap).toList();
      final filteredGroups = filterGroups(allGroups);
      return _dupOutcome('内容相同（sha256）', groupIds, mode,
          totalGroups: filteredGroups.length,
          capped: filteredGroups.length > groupIds.length,
          hint: hasActiveIgnoreFingerprint(deps.db)
              ? null
              : cleanupActionHint(filteredGroups.length));
    case 'pixel':
    case 'semantic':
      final report = await dedupScan(deps.db);
      final ignored = hasActiveIgnoreFingerprint(deps.db);
      // B1-6：主 key 未变但成员关系重算，或还在入库/识别——结果只是快照。
      final snapshot = report.stale ||
          deps.libraryState?.readiness == LibraryReadiness.ingesting;
      if (scope == 'pixel') {
        // 展示组 / keep 映射 / 提示计数同一份过滤后列表（#11 隐式参照收窄）。
        final groups = filterGroups(
            [for (final g in report.dupGroups) g.members]);
        final visible = groups.expand((ids) => ids).toSet();
        final keep = {
          for (final g in report.dupGroups)
            if (visible.contains(g.members.first)) g.members.first: g.keep,
        };
        return _dupOutcome('近重复（pHash≤6 ∪ dHash≤4）', groups, mode,
            keep: keep,
            hint: ignored
                ? null
                : cleanupActionHint(groups.length, stale: snapshot));
      }
      // 语义同款：提示计数随过滤后组数走，避免「显示 1 组、说 40 组」。
      final groups = filterGroups([for (final g in report.simGroups) g.members]);
      return _dupOutcome('语义相似（cos≥0.94）', groups, mode,
          hint: ignored
              ? null
              : cleanupActionHint(groups.length, stale: snapshot));
    case 'burst':
      final withHash = deps.db.photoMeta.listAll()
          .where((m) => m.phash != null)
          .toList();
      final timed = withHash.where((m) => m.shootTime != null).toList();
      final skipped = withHash.length - timed.length;
      final groups = filterGroups(groupByPairs(burstPairs(timed)));
      return _dupOutcome('连拍带（pHash≤8 且间隔≤10秒）', groups, mode,
          hint: hasActiveIgnoreFingerprint(deps.db)
              ? null
              : cleanupActionHint(groups.length),
          note: skipped > 0 ? '$skipped 张照片没有拍摄时间，未参与连拍配对' : null);
  }
  return const ToolOutcome('校验错误：scope 非法');
}

/// find_duplicates 四 scope 共用出口（T13⑨）：summary/detail 双模式 +
/// 代表图脚手架，四分支文案只差 [label]/[keep] 模板参数（输出逐字节同）。
ToolOutcome _dupOutcome(String label, List<List<String>> groups, String mode,
    {Map<String, String> keep = const {},
    int? totalGroups,
    bool capped = false,
    String? hint,
    String? note}) {
  final (reps, appended) = _showReps(groups);
  // B3-9：展示序号按 reps 下标——「上面第 N 张」与屏幕上图行逐位对应；
  // id 仍留在括号里供模型寻址。零组不出行。
  final repOrdinal = <String, int>{};
  for (var i = 0; i < reps.length; i++) {
    repOrdinal.putIfAbsent(reps[i], () => i + 1);
  }
  final allIds = groups.expand((g) => g).toList();
  // T4：零组不出行；提示落正文而非新协议字段，循环现有回执通道原样送模型。
  final tail = groups.isEmpty ? '' : (hint == null ? '' : '\n\n$hint');
  // K1：与组数无关的披露行（连拍跳过张数），零组也出。
  final noteLine = note == null ? '' : '\n（$note）';

  if (mode == 'summary') {
    // 组摘要模式：简洁描述 + 代表图
    final buf = StringBuffer('$label${groups.length} 组共 ${allIds.length} 张\n');
    for (final (gi, g) in groups.take(10).indexed) {
      final repsHere = g.take(2).toList();
      final ordinals = repsHere.map((id) => '上面第 ${repOrdinal[id]} 张').join('、');
      final ids = repsHere.join(' ');
      buf.writeln('组${gi + 1}：${g.length}张，代表$ordinals（$ids）');
    }
    // T2：截断披露用真实数；「已展示 X（共 Y）」零命中/未截断不出。
    if (groups.length > 10) {
      buf.write('（已展示 10 组（共 ${totalGroups ?? groups.length}），其余已省略）');
    }
    final shown = groups.isEmpty ? '' : '（本次已展示 ${reps.length} 张）';
    return ToolOutcome('$buf$appended$shown$noteLine$tail',
        showPhotoIds: reps,
        candidateIds: allIds,
        candidateHitCount: allIds.length,
        candidateCapped: capped);
  }
  // detail 模式（现有行为）
  final shown = groups.isEmpty ? '' : '（本次已展示 ${reps.length} 张）';
  return ToolOutcome(
    '${fmtGroups(label, groups, keep: keep, totalGroups: totalGroups)}$appended$shown$noteLine$tail',
    showPhotoIds: reps,
    candidateIds: allIds,
    candidateHitCount: allIds.length,
    candidateCapped: capped,
  );
}

/// 格式化重复/相似组（pixel/semantic/burst 共用）。
/// [keep] 映射：组首成员 → dedupScan 判定的保留 id（通常等于组首，但
/// 当 lapVar 判定不同时，显示值来自 g.keep 而非 g.first）。
String fmtGroups(String label, List<List<String>> groups,
    {Map<String, String> keep = const {}, int? totalGroups}) {
  if (groups.isEmpty) return '$label：无组';
  final buf = StringBuffer('$label：${groups.length} 组\n');
  for (final (gi, g) in groups.take(30).indexed) {
    // 序号与 id 之间必须留空格：真机 10-05 实证 ①100000723 贴连时 GLM
    // 会多数一个零（10000000723 ≠ 1000000723，三次全错）；分行查询行
    // （id 独立成段）零失误。空格即够。
    final members = [
      for (final (mi, id) in g.take(AppConfig.dedupGroupCap).indexed)
        '${_circ(mi + 1)} $id',
    ].join('  ');
    final keepId = keep[g.first];
    final ki = keepId == null ? -1 : g.indexOf(keepId);
    buf.writeln('组${gi + 1}（${g.length}张）：$members'
        '${ki >= 0 ? ' → 保留${_circ(ki + 1)}（清晰度最高）' : ''}'
        '${g.length > AppConfig.dedupGroupCap ? ' …' : ''}');
  }
  if (groups.length > 30) {
    buf.write('（已展示 30 组（共 ${totalGroups ?? groups.length}），其余已省略）');
  }
  return buf.toString();
}

String _circ(int n) => switch (n) {
      _ when n >= 1 && n <= 10 =>
        const ['①', '②', '③', '④', '⑤', '⑥', '⑦', '⑧', '⑨', '⑩'][n - 1],
      _ => '$n.',
    };

/// 连拍配对（K1）：入参须已有 pHash 与拍摄时间；按拍摄时间升序，每张只与
/// 其后 10 秒窗内的照片比 pHash（≤8），不再全库两两比、也没有张数硬帽。
/// 阈值与旧全配对一致；返回 (早, 晚) 对，经并查集聚组后与配对方向无关。
/// ponytail: 同一秒内上千张（date_added 聚簇的截图库）窗内仍是 O(k²)，
/// 真撞上再按秒分桶。
List<(String, String)> burstPairs(List<PhotoMeta> eligible) {
  final s = [...eligible]
    ..sort((a, b) => a.shootTime!.compareTo(b.shootTime!));
  final pairs = <(String, String)>[];
  for (var i = 0; i < s.length; i++) {
    final ti = s[i].shootTime!;
    for (var j = i + 1; j < s.length; j++) {
      // 升序后「后者 − 前者」≥0；inSeconds 截断与旧实现同口径（10.9 秒
      // 算 10 秒，仍配对）。方向别写反：早.difference(晚) 是负数，恒不越窗。
      if (s[j].shootTime!.difference(ti).inSeconds > 10) break;
      if (hammingDistance(s[i].phash!, s[j].phash!) <= 8) {
        pairs.add((s[i].id, s[j].id));
      }
    }
  }
  return pairs;
}

/// 从重复组提取展示代表（前 6 组的前 2 张，上限 12 张）。
/// 返回 (showPhotoIds, appendedText)。appendedText 为「（展示前 6 组代表图，还有 K 组未展示）」或空。
(List<String>, String) _showReps(List<List<String>> groups) {
  if (groups.isEmpty) return (const [], '');
  final takeGroups = groups.length.clamp(1, 6);
  final reps = <String>[];
  for (final g in groups.take(takeGroups)) {
    reps.addAll(g.take(2));
    if (reps.length >= kViewCap) break; // 12 张上限
  }
  final appended = groups.length > 6
      ? '（展示前 6 组代表图，还有 ${groups.length - 6} 组未展示）'
      : '';
  return (reps, appended);
}
