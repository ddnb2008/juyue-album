/// 查询类工具：query_photos（结构化过滤）+ library_overview（聚合）。
library;

import 'package:flutter/foundation.dart' show kDebugMode;

import '../../domain/photo_meta.dart';
import 'agent_tools.dart'
    show
        AgentToolDef,
        LibraryReadiness,
        ToolDeps,
        ToolOutcome,
        ToolRisk,
        personRosterLabelLines,
        resolvePersonRef,
        sanitizeCell,
        sanitizeName;
import 'tool_impl_view.dart' show fenceUntrusted;

const int kToolResultCap = 50;

/// AB-SEAM：仅调试包生效的对照开关——覆盖内联 OCR 预算，供设备 A/B 量
/// 预算大小对慢尾步的影响。release 中 kDebugMode 常量折叠为 false，恒为 0。
final int kInlineOcrBudgetOverride =
    kDebugMode ? const int.fromEnvironment('INLINE_OCR_BUDGET') : 0;

/// 展示缩略图上限（与 tool_impl_view 的 kShowCap 同值；此处独立常量
/// 避免反向依赖）。#196：不再是「≤9 全附、>9 全不附」的悬崖——恒取前 12。
const int _kQueryShowCap = 12;

/// #195：candidateIds（本轮治理候选集）上限——行展示封顶 50，候选集
/// 允许 4 倍窗口；超出的部分不进治理面（覆盖度提示不再被一次无界
/// 查询撑爆），正文注明截断。
const int _kCandidateCap = kToolResultCap * 4;

/// B1-2：零命中三态统一提示。只认库状态事实与活行计数，不回显
/// id/文件名/路径；已入库真没找到时返回空串，由各工具原文自纠。
String zeroHitNotice(ToolDeps deps) {
  switch (deps.libraryState?.readiness) {
    case LibraryReadiness.ingesting:
      return '库内还在入库/识别，当前只查到已落库的照片'
          '（${deps.libraryState!.livePhotos} 张）；可稍后再问。';
    case LibraryReadiness.unavailable:
      return '资料库暂不可用，本次结果未完成核对。';
    case LibraryReadiness.empty:
    case LibraryReadiness.settled:
    case null:
      break;
  }
  if (deps.db.photoMeta.count() == 0) {
    return '库内还没有照片，请先到相册页扫描入库或等待扫描完成。';
  }
  return '';
}

final List<AgentToolDef> queryAndOverviewTools = [
  AgentToolDef(
    'query_photos',
    '按结构化条件过滤照片库：时间窗/域/簇/事件/媒介/载体/GPS/目录/文件名/用户标签/人物/收藏/媒体类型。计数或统计类问题优先用本工具（比语义检索快、省额度）。结果按拍摄时间从新到旧排列。',
    {
      'type': 'object',
      'properties': {
        'time_start': {'type': 'string', 'description': '起始日 YYYY-MM-DD（含），设备本地时区'},
        'time_end': {'type': 'string', 'description': '结束日 YYYY-MM-DD（含）'},
        'domain': {'type': 'string', 'enum': ['photo', 'screenshot', 'document']},
        'kind': {'type': 'string', 'enum': ['image', 'video'],
            'description': '媒体类型：image=图片/截图，video=视频（缺省不过滤）'},
        'cluster_id': {'type': 'string', 'description': '簇 id（c 开头编号，取自工具结果簇列，勿编造）'},
        'event_key': {'type': 'string', 'description': '事件 key'},
        'media_source': {'type': 'string', 'enum': ['camera', 'screenshot', 'scan', 'saved']},
        'carrier': {'type': 'string', 'enum': ['doc', 'screen', 'visual', 'lowconf'],
            'description': '载体（SO 判定）：doc=文档 paper/screen=屏幕截图/visual=其他画面/lowconf=低置信'},
        'has_gps': {'type': 'boolean'},
        'dir_name': {'type': 'string', 'description': '顶级目录名'},
        'file_name': {'type': 'string', 'description': '文件名包含匹配（不区分大小写，含扩展名，如 IMG_2024 或 .pdf）'},
        'tag': {'type': 'string', 'description': '用户手打标'},
        'person': {'type': 'string', 'description': '人物名字或称呼（如「妈妈」或「人物2」）；未命名人物填 list_people 里的称呼，如人物2。过滤该人物的照片'},
        'is_favorite': {'type': 'boolean', 'description': '过滤收藏状态（true=仅收藏，false=仅非收藏）'},
        'limit': {'type': 'integer', 'description': '默认 20，上限 50'},
      },
    },
    queryPhotos,
    statusLabel: '筛选',
    risk: ToolRisk.read,
  ),
  AgentToolDef(
    'library_overview',
    '照片库总览统计：各域数量/簇命名情况/事件数/活跃天数/散图率/相册与标签数。计数问题（库里多少张/多少簇）优先用本工具，不要走语义检索。',
    {'type': 'object', 'properties': {}},
    libraryOverview,
    statusLabel: '盘点',
    risk: ToolRisk.read,
  ),
];

/// #12：query_photos 参数校验（信任边界=LLM 产出的 JSON）。类型错给
/// 固定中文校验行（organize 批 _guardStr 同款口径）、枚举错回合法值
/// 列表——错值不再 TypeError 穿成「工具执行失败」英文栈，也不再静默
/// 落「命中 0 张」的自愈式错答。
String? _queryArgError(Map<String, dynamic> a) {
  for (final k in const [
    'time_start', 'time_end', 'domain', 'kind', 'cluster_id', 'event_key',
    'media_source', 'carrier', 'dir_name', 'file_name', 'tag', 'person',
  ]) {
    if (a[k] != null && a[k] is! String) return '校验错误：$k 必须是字符串';
  }
  for (final k in const ['has_gps', 'is_favorite']) {
    if (a[k] != null && a[k] is! bool) return '校验错误：$k 必须是布尔值';
  }
  final limit = a['limit'];
  if (limit != null &&
      limit is! num &&
      !(limit is String && int.tryParse(limit) != null)) {
    return '校验错误：limit 必须是整数';
  }
  const domainVals = ['photo', 'screenshot', 'document'];
  if (a['domain'] is String && !domainVals.contains(a['domain'])) {
    return '校验错误：domain 仅支持 ${domainVals.join('/')}';
  }
  const kindVals = ['image', 'video'];
  if (a['kind'] is String && !kindVals.contains(a['kind'])) {
    return '校验错误：kind 仅支持 ${kindVals.join('/')}';
  }
  const srcVals = ['camera', 'screenshot', 'scan', 'saved'];
  if (a['media_source'] is String && !srcVals.contains(a['media_source'])) {
    return '校验错误：media_source 仅支持 ${srcVals.join('/')}';
  }
  const carrierVals = ['doc', 'screen', 'visual', 'lowconf'];
  if (a['carrier'] is String &&
      !carrierVals.contains((a['carrier'] as String).toLowerCase())) {
    return '校验错误：carrier 仅支持 ${carrierVals.join('/')}';
  }
  return null;
}

Future<ToolOutcome> queryPhotos(Map<String, dynamic> a, ToolDeps deps) async {
  // #12：信任边界先校验，错参给可自愈的固定校验行
  final argErr = _queryArgError(a);
  if (argErr != null) return ToolOutcome(argErr);

  final limitRaw = a['limit'];
  final limit = ((limitRaw is String
              ? int.tryParse(limitRaw)
              : limitRaw is num
                  ? limitRaw.toInt()
                  : null) ??
          20)
      .clamp(1, kToolResultCap);
  final rawTs = a['time_start'] as String?;
  final rawTe = a['time_end'] as String?;
  DateTime? ts = parseDate(rawTs);
  DateTime? te = parseDate(rawTe);
  if (te != null) te = te.add(const Duration(days: 1)); // 含当天
  // #71：日期回显只报字段名不回显原值——原值（可能复制自用户文本/文件名）
  // 是注入面，字段名已足够模型自纠。
  final droppedDates = <String>[
    if (rawTs != null && ts == null) 'time_start',
    if (rawTe != null && te == null) 'time_end',
  ];
  final domain = a['domain'] as String?;
  final kind = a['kind'] as String?;
  final clusterId = a['cluster_id'] as String?;
  final eventKey = a['event_key'] as String?;
  final mediaSource = a['media_source'] as String?;
  final carrier = (a['carrier'] as String?)?.toLowerCase();
  final hasGps = a['has_gps'] as bool?;
  final dirName = a['dir_name'] as String?;
  final fileName = a['file_name'] as String?;
  final tag = a['tag'] as String?;
  final personName = a['person'] as String?;
  final isFavorite = a['is_favorite'] as bool?;

  final clusterOf = deps.db.clusterDao.loadMembership();
  final clusterNames = clusterNamesMap(deps);
  final eventIds = eventKey == null
      ? null
      : deps.db.eventDao.photoIdsOfEvent(eventKey); // A14③ 点查替全表
  final tagIds = tag == null ? null : deps.db.userAlbum.photoIdsWithTag(tag).toSet();

  // B3-1：与人物工具共用 resolvePersonRef——精确名字/称呼/id/前缀一套口径。
  Set<String>? personPhotoIds;
  if (personName != null && personName.trim().isNotEmpty) {
    // P5：名册一条 SQL；第三列改为活照片数，与 list_people 同口径（原为脸数）。
    final people = deps.db.faceDao.livePeopleLite();
    final q = personName.trim();
    final matched = resolvePersonRef(q, people);
    if (matched.length > 1) {
      final matches = [
        for (final (id, name, _) in people)
          if (matched.contains(id)) (id, name, 0),
      ];
      return ToolOutcome(
          '人物「${sanitizeCell(q)}」匹配到 ${matched.length} 位（重名/前缀）。请改用称呼或名字指定：\n'
          '${personRosterLabelLines(matches, cap: 10, withSize: false)}',
          dateFilterDropped: droppedDates.isNotEmpty);
    }
    if (matched.isEmpty) {
      // #193：错误路径的人物花名册封顶——不做全量披露面
      final lines = personRosterLabelLines(people, cap: 20);
      final more = people.length > 20 ? '\n…等共 ${people.length} 位人物' : '';
      return ToolOutcome(people.isEmpty
          ? '没找到人物「${sanitizeCell(q)}」。当前库还没有已识别人物。'
          : '没找到人物「${sanitizeCell(q)}」。当前人物：\n$lines$more',
          dateFilterDropped: droppedDates.isNotEmpty);
    }
    personPhotoIds = deps.db.faceDao.photoIdsOfPerson(matched.first);
  }

  var hits = <PhotoMeta>[];
  var scanned = 0;
  // P7：轮内快照（升序）扫全表，扫完再按最新在前排序——结果与逐次
  // listAll(newestFirst: true) 同序。
  for (final m in deps.photoMetas()) {
    // #106：定期让事件轮回气——全表同步扫描无 await 会使 loop 的
    // roundTimeout 永远无法触发（Future.timeout 只在事件循环空闲时可能）。
    if (++scanned % 100 == 0) await Future<void>.delayed(Duration.zero);
    final t = m.exifTime;
    if (ts != null && (t == null || t.isBefore(ts))) continue;
    if (te != null && (t == null || !t.isBefore(te))) continue;
    if (domain != null && m.modality.name != domain) continue;
    // #194：视频不再混充照片——kind 过滤 + 行内视频标记 + 总览分列
    if (kind != null && m.kind != kind) continue;
    if (clusterId != null && clusterOf[m.id] != clusterId) continue;
    if (eventIds != null && !eventIds.contains(m.id)) continue;
    if (mediaSource != null && m.mediaSource.name != mediaSource) continue;
    if (carrier != null &&
        (m.carrier == null || m.carrier!.toLowerCase() != carrier)) {
      continue;
    }
    if (hasGps != null && ((m.gpsLat != null) != hasGps)) continue;
    if (dirName != null && m.dirName != dirName) continue;
    if (tagIds != null && !tagIds.contains(m.id)) continue;
    if (personPhotoIds != null && !personPhotoIds.contains(m.id)) continue;
    if (isFavorite != null && m.isFavorite != isFavorite) continue;
    hits.add(m);
  }
  hits = _sortNewestFirst(hits);
  if (fileName != null && fileName.trim().isNotEmpty) {
    final needle = fileName.trim().toLowerCase();
    hits = hits
        .where((m) => (m.fileName ?? '').toLowerCase().contains(needle))
        .toList();
  }
  final allIds = hits.map((m) => m.id).toList();
  final showIds = allIds.take(_kQueryShowCap).toList();
  // #195：治理候选集封顶——无界 id 列表会一次性撑爆整轮覆盖度义务
  final govIds =
      allIds.length > _kCandidateCap ? allIds.sublist(0, _kCandidateCap) : allIds;
  // #83：文件名仅当查询自带 file_name 过滤时回显（用户已给出名字，回显
  // 无增量披露）；普通查询不出设备侧文件名（数据最小化/风控面）。
  // P9：file_name 过滤零命中=全库文件名都不含，照实说，不劝「放宽条件」
  // （模型会连试三个变体）；其它过滤的零命中文案不变。
  final hasFileName = fileName != null && fileName.trim().isNotEmpty;
  final baseText = hits.isEmpty && hasFileName
      ? kFileNameZeroHit
      : _lines(hits, limit, clusterNames, clusterOf,
          includeFileName: hasFileName);
  // #321：丢弃日期的提示放在结果行之前——先读 caveats 再读数据，
  // 「可放宽条件」的建议不再与「日期过滤未生效」矛盾
  var text = droppedDates.isEmpty
      ? baseText
      : '注意：日期参数 ${droppedDates.join('、')} 无法识别，本次未按日期过滤。\n$baseText';
  // B3-9：兑现回执「已展示 N 张」承诺——恰好等于上限时也说数，零命中不加。
  if (hits.isNotEmpty) {
    final displayedCount = hits.length > limit ? limit : hits.length;
    text = '$text（本次已展示 $displayedCount 张）';
  }
  final notice = zeroHitNotice(deps);
  if (hits.isEmpty && notice.isNotEmpty) text = notice;

  // T4：参数时间窗回显（仅当成功解析出有效窗口时）。畸形日期已在
  // droppedDates 中报告，此处不重复。
  final echoLine = paramWindowEchoLine(ts, te);
  if (echoLine != null) {
    text = '$echoLine\n$text';
  }

  text = appendDocInlineOcr(text, hits, deps);

  // LB-3：模型常发空串参数，显式回告「空=未过滤」，零过滤语义不变。
  if (fileName != null && fileName.trim().isEmpty) {
    text = '$text\nfile_name 为空，未按文件名过滤';
  }

  // S2-F2：file_name 是文件名子串匹配，零命中不等于记录不存在——
  // 在决策点补一行引导，避免模型把 0 命中当成 id 查询的反证。
  if (hits.isEmpty && fileName != null && fileName.trim().isNotEmpty) {
    text = '$text\n'
        'file_name 为文件名子串匹配（含扩展名），0 命中不代表记录不存在；建议改用日期窗口、簇名或语义检索再查。';
  }

  return ToolOutcome(text,
      showPhotoIds: showIds,
      candidateIds: govIds,
      candidateHitCount: allIds.length,
      candidateCapped: govIds.length < allIds.length,
      dateFilterDropped: droppedDates.isNotEmpty);
}

/// 文档类候选 OCR 内联（query_photos/search_photos 共享单真源）。
/// 文档模态优先、carrier=doc 的非文档（文档截图）随后——共用 6000 字符
/// 预算，真文档先占额不被截图饿死；超出时只报字数+提示 get_photo_details。
/// 2026-11-30 设备对照（每臂两轮）：30000→消化请求约 82 KB、20 秒无首字节被
/// 守卫切断出错；6000→约 45 KB、12～13 秒两轮正常且不多走一步。
/// ponytail: 文档回答若退化，再以 12000 做三臂对照；调试包覆盖接缝即量测 instrument。
/// [displayed] 顺序即优先级；返回原文本或追加内联段的文本。
String appendDocInlineOcr(String text, Iterable<PhotoMeta> displayed,
    ToolDeps deps, {int? budget}) {
  const kInlineOcrBudget = 6000;
  final limit = budget ??
      (kInlineOcrBudgetOverride > 0
          ? kInlineOcrBudgetOverride
          : kInlineOcrBudget);
  final docIds = [
    for (final m in displayed)
      if (m.modality == MediaModality.document) m.id,
    for (final m in displayed)
      if (m.modality != MediaModality.document &&
          m.carrier?.toLowerCase() == 'doc')
      m.id,
  ];
  if (docIds.isEmpty) return text;
  final ocrBuf = StringBuffer();
  var usedChars = 0;
  for (final id in docIds) {
    final ocr = deps.db.ocrMeta.get(id);
    if (ocr == null || ocr.status != 'done' && ocr.status != 'imported') {
      final line = '$id ocr:未完成';
      if (usedChars + line.length + 1 <= limit) {
        ocrBuf.writeln(line);
        usedChars += line.length + 1;
      }
      continue;
    }
    final ocrText = ocr.text.trim();
    if (ocrText.isEmpty) {
      final line = '$id ocr:0字';
      if (usedChars + line.length + 1 <= limit) {
        ocrBuf.writeln(line);
        usedChars += line.length + 1;
      }
      continue;
    }
    // 预估本条开销：分隔行 + 围栏包裹文本
    final fenced = fenceUntrusted(ocrText, 100000);
    final sectionSize = '--- $id OCR ---\n'.length + fenced.length + 1;
    if (usedChars + sectionSize <= limit) {
      ocrBuf.writeln('--- $id OCR ---');
      ocrBuf.writeln(fenced);
      usedChars += sectionSize;
    } else {
      // 预算耗尽：后续文档候选只报字数
      final line = '$id ocr:${ocrText.length}字（get_photo_details 读全文）';
      ocrBuf.writeln(line);
      usedChars += line.length + 1;
    }
  }
  if (ocrBuf.isNotEmpty) {
    return '$text\n\n${ocrBuf.toString().trimRight()}';
  }
  return text;
}

Future<ToolOutcome> libraryOverview(Map<String, dynamic> a, ToolDeps deps) async {
  final metas = deps.db.photoMeta.listAll();
  final memberOf = deps.db.clusterDao.loadMembership();
  final byMod = <MediaModality, int>{};
  final days = <String>{};
  var strays = 0;
  var videos = 0;
  var scanned = 0;
  for (final m in metas) {
    // #106：同 queryPhotos——聚合扫描定期回气
    if (++scanned % 100 == 0) await Future<void>.delayed(Duration.zero);
    // A26：三遍历并一（byMod/散图/活跃天一趟算完）
    byMod[m.modality] = (byMod[m.modality] ?? 0) + 1;
    if (m.kind == 'video') videos++; // #194：总览如实分列视频
    if (!memberOf.containsKey(m.id)) strays++;
    final st = m.shootTime;
    if (st != null) {
      days.add('${st.year}-${st.month.toString().padLeft(2, '0')}-'
          '${st.day.toString().padLeft(2, '0')}');
    }
  }
  // #51：簇计数取活成员覆盖面（loadMembership 已按 photo_meta deleted=0
  // 过滤）——成员全软删的簇不再虚报「簇 N 个」，同一句话不再活数/死数混报。
  final liveCids = memberOf.values.toSet();
  final liveClusters = [
    for (final c in deps.db.clusterDao.listAll())
      if (liveCids.contains(c.clusterId)) c,
  ];
  // B1-4：K/S 只从 loadMembership 的活成员按 cid 计数；memberIds(cid) 不过滤
  // deleted=0，禁用。
  final liveMemberCounts = <String, int>{};
  for (final cid in memberOf.values) {
    liveMemberCounts[cid] = (liveMemberCounts[cid] ?? 0) + 1;
  }
  final multiClusters =
      liveCids.where((cid) => (liveMemberCounts[cid] ?? 0) >= 2).length;
  final tagKinds = deps.db.db
      .select('SELECT COUNT(DISTINCT tag) c FROM user_tag')
      .first['c'] as int;
  final dedupMerged = deps.db.db
      .select('SELECT COUNT(*) c FROM dedup_merge')
      .first['c'] as int;
  final buf = StringBuffer('库总览：\n');
  buf.writeln('共 ${metas.length} 张（其中视频 $videos 张）'
      '（${byMod.entries.map((e) => '${e.key.label} ${e.value}').join(' / ')}）');
  buf.writeln('簇 ${liveClusters.length} 个'
      '（其中多张分类 $multiClusters 个、'
      '单张待归类 ${liveCids.length - multiClusters} 个；'
      '已命名 ${liveClusters.where((c) => c.named != 0).length}）；散图 $strays 张');
  buf.writeln('事件 ${deps.db.eventDao.countEvents()} 个；'
      '旅行 ${deps.db.eventDao.listTravels().length} 个；活跃天数 ${days.length}');
  buf.writeln('用户相册 ${deps.db.userAlbum.listAlbums().length} 个；'
      '用户标签 $tagKinds 种；'
      '已合并重复 $dedupMerged 条（含已清理的历史记录）');
  return ToolOutcome(buf.toString());
}

// ---- 共享格式化（impl_search/view 复用） ----

// 单元格净化见 agent_tools.dart sanitizeCell / neutralizeInstructionPrefix
// （安全批次 2 S3 提为共享，事件/人物/时间窗标签同一入口）。

// B3-1：人物花名册改走 agent_tools.personRosterLabelLines（未命名不出 id）。

/// 簇名表（clusterId → 已命名簇名；未命名簇不进表，显示层走
/// 「未命名簇(cid)」兜底）。impl_query/view 三站点共用。
/// #197：在源头净化——view 等共享消费者不再各自裸插 raw name
/// （此前 view:94/:129 绕过 sanitizer 的旁路随源头净化一并关死）。
Map<String, String> clusterNamesMap(ToolDeps deps) => {
      for (final c in deps.db.clusterDao.listAll())
        if (c.name != null)
          c.clusterId: sanitizeName(c.name!),
    };

/// 日期参数解析（query/search 共用）。B1-8 放宽：trim 后接受同一种
/// 分隔符的 - / . 写法（月/日 1–2 位）、8 位紧凑写法，均允许 T/空格起的
/// 时间后缀并忽略之；月/日不补零也能认。认不出返 null=该过滤不生效，
/// DateTime 回比照旧拦 02-30 一类历法错位。年月/月日/相对词仍为 null。
DateTime? parseDate(String? s) {
  if (s == null) return null;
  final t = s.trim();
  final m = RegExp(r'^(\d{4})([-/.])(\d{1,2})\2(\d{1,2})(?:[T ].*)?$')
          .firstMatch(t) ??
      RegExp(r'^(\d{4})(\d{2})(\d{2})(?:[T ].*)?$').firstMatch(t);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  // 分隔符形态 group3=月/group4=日；紧凑形态 group2=月/group3=日。
  final mo = int.parse(m.group(m.groupCount == 4 ? 3 : 2)!);
  final d = int.parse(m.group(m.groupCount == 4 ? 4 : 3)!);
  final dt = DateTime(y, mo, d);
  // A7：DateTime 会静默规整非法日期（02-30→03-02），回比拦截——
  // 调用方以 null 为「该过滤不生效」，窗口不悄悄偏移
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

String fmtDate(DateTime? t) => t == null
    ? '无时间'
    : '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// 参数时间窗回显行（query/search 共用）。仅在调用方确实传了 time_start/
/// time_end 且解析成功时返回非空行；畸形日期走既有回显，此处返回 null
/// 避免重复报错。te 已 +1 天含当天，显示时回减 1 天让「止」对用户有意义。
String? paramWindowEchoLine(DateTime? ts, DateTime? te) {
  if (ts == null && te == null) return null;
  final displayEnd = te?.subtract(const Duration(days: 1));
  final start = ts == null ? null : _ymd(ts);
  final end = displayEnd == null ? null : _ymd(displayEnd);
  return '本次过滤窗：${start ?? '…'}~${end ?? '…'}（含当天）';
}

String _ymd(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 媒介来源中文标签（工具行措辞，配套 prompt 守则 7）。
String sourceLabel(MediaSource s) => switch (s) {
      MediaSource.camera => '相机拍摄',
      MediaSource.screenshot => '系统截图',
      MediaSource.scan => '扫描件',
      MediaSource.saved => '保存图',
    };

/// 与 listAll(newestFirst: true) 同序：exif_time 空值垫底，否则降序；并列不保证。
/// P7：快照是升序输入，扫描完对命中行排一次。
List<PhotoMeta> _sortNewestFirst(List<PhotoMeta> hits) =>
    [...hits]..sort((a, b) {
        final ta = a.exifTime, tb = b.exifTime;
        if (ta == null && tb == null) return 0;
        if (ta == null) return 1;
        if (tb == null) return -1;
        return tb.compareTo(ta);
      });

const String kFileNameZeroHit = '命中 0 张（全库文件名都不含这个关键词，可以直接告诉用户没找到）';

/// 统一行格式 + 截断注明（spec §3.3：单工具结果封顶 50）。
/// includeFileName（#83）：仅 file_name 过滤查询回显文件名，其余查询省略。
String _lines(List<PhotoMeta> hits, int limit, Map<String, String> clusterNames,
    Map<String, String> clusterOf,
    {required bool includeFileName}) {
  final buf = StringBuffer();
  if (hits.isEmpty) return '命中 0 张（可放宽条件重试）';
  for (final m in hits.take(limit)) {
    final cid = clusterOf[m.id];
    // 守则7：编号允许出现在工具结果（模型 rename/album 寻址锚点），仅用户
    // 回复禁编号。2026-10-05 人话化批曾误剥 cid 致 rename_cluster 结构性死锁。
    final rawName = clusterNames[cid] ?? '未命名簇';
    final cl = cid == null ? '散图' : '$rawName($cid)';
    buf.writeln('${m.id} | ${fmtDate(m.exifTime)} | $cl | '
        '${m.modality.label} | ${sourceLabel(m.mediaSource)}'
        '${m.gpsLat != null ? ' | GPS' : ''}'
        '${m.kind == 'video' ? ' | 视频' : ''}' // #194：行内视频标记
        '${includeFileName && m.fileName != null ? ' · ${sanitizeCell(m.fileName!)}' : ''}');
  }
  if (hits.length > limit) {
    buf.write('（共 ${hits.length} 张，显示前 $limit——需要更多可调大 limit 或分日查询）');
  } else {
    buf.write('（共 ${hits.length} 张）');
  }
  if (hits.length > _kCandidateCap) {
    // #195：候选集截断如实注明
    buf.write('\n（候选范围过宽，本轮候选按前 $_kCandidateCap 个计——建议加过滤条件缩小范围）');
  }
  return buf.toString();
}
