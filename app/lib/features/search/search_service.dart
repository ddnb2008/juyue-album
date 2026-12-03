/// 检索服务：search() 分发 + v3 链实现（2026-09 S3a 移植底盘）。
///
/// 现役口径（2026-09-29 审计批同步）：
/// - 默认 v21（retrieval_v21.dart）：tongyi 词+？ × visual_vec 与
///   text-embedding 标准版 × ocr_full_vec 双通道；
/// - v3（本文件 _searchV3）：簇折叠 + 窗口 VLM 复核（legacy A/B）。
/// Doubao 向量 2026-09-17 退役；文本通道 2026-09-27 由 flash 切标准版。
/// v2 rerank 链 2026-10-08 移除（生产恒 v21，setMode 零调用，纯死代码）。
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../../core/db/vec_store.dart';

import '../../core/config/app_config.dart';
import '../../features/local_mode/active_mode.dart';
import '../../features/local_mode/local_retrieval.dart';
import 'time_query.dart';
import '../../core/db/app_database.dart';
import '../../data/embedding/embedding_client.dart';
import '../../data/embedding/text_emb_v3.dart';
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/llm/no_result_judge.dart';
import 'retrieval_v21.dart';
import 'retrieval_v21_logic.dart';

/// 检索结果条目。
class SearchItem {
  const SearchItem({
    required this.photoId,
    required this.score,
    this.source = 'v21', // 默认值仅文档用途，生产路径均显式设置 source
  });

  final String photoId;

  /// 召回余弦（排序键）。
  final double score;

  /// 'v21' | 'vis'（降级）| 'cluster'/'single'/'group'（v3）| 'ocr' | 'tag' | 'sib' | 'local_fused'（本地档融合）。
  final String source;
}

/// 检索结果。
class SearchResult {
  const SearchResult({
    required this.query,
    required this.verdict,
    required this.items,
    required this.imagesSent,
    required this.cacheHits,
    required this.tier,
    required this.degraded,
    this.mode = 'v21',
    this.cause,
    this.windowDropped = 0,
  });

  final String query;

  /// 'ok' | 'no_result' | 'degraded'（仅向量候选，未验证）。
  final String verdict;
  final List<SearchItem> items;

  /// 本次实际送出的图片数（预算口径）。
  final int imagesSent;

  /// 命中持久缓存的候选数。
  final int cacheHits;

  /// 'tier1' | 'tier2' | 'vector_only' | 'v18'（v3）。
  final String tier;

  /// 预算耗尽降级（仅向量模式）。
  final bool degraded;

  /// 降级/空结果归因（如预算耗尽、判官故障），供调用方区分空语料与链路降级。
  final String? cause;

  /// 'v21'（默认，双通道链）| 'v3'（簇折叠+代表窗验）| 'local'（本地档检索）。
  final String mode;

  /// A5（2026-11-15）：时间窗收口丢弃数——postProcessV21 窗过滤前后
  /// 差值（活行过滤之后计）。0=无窗或未触发；供工具层披露「窗外候选」。
  final int windowDropped;

}

/// 每日图片预算（SharedPreferences 由调用方持久化，此处只做计数器接口）。
class ImageBudget {
  ImageBudget({this.dailyLimit = 300, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final int dailyLimit;
  int _used = 0;
  // #316：日历日键——跨自然日后首次访问自动清零（原实现进程不重启
  // 就永不重置，第二天全部请求被昨日计数拒绝）。_clock 可注入（测试锁跨天）。
  String _day = '';
  final DateTime Function() _clock;

  String _dayKey(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';

  void _rollover() {
    final today = _dayKey(_clock());
    if (today != _day) {
      _day = today;
      _used = 0;
    }
  }

  int get used {
    _rollover();
    return _used;
  }

  int get remaining {
    _rollover();
    return math.max(0, dailyLimit - _used);
  }

  bool get exhausted => remaining <= 0;

  void consume(int n) {
    _rollover();
    _used += n;
  }
}

class SearchService {
  SearchService({
    required this.db,
    required this.embedder,
    this.judge,
    this.budget,
    String? ocrEmbKey,
    this.localRunnerFactory,
    this.v21RunnerFactory,
  }) : _ocrEmbKey = ocrEmbKey; // ignore: prefer_initializing_formals

  final AppDatabase db;
  final EmbeddingClient embedder;
  final NoResultJudge? judge;
  final ImageBudget? budget;

  /// v3 文本通道嵌入 key（DashScope；与判官同账号，构造时注入）。
  final String? _ocrEmbKey;

  /// 本地档 runner 工厂（生产注入 EggTextEmbed 构造逻辑；测试可 mock）。
  /// 允许返 null（模型缺失时降级）。
  final Future<LocalRetrievalRunner?> Function()? localRunnerFactory;

  /// V21Runner 构造接缝（可选，仅测试注入假 runner；生产 null=默认构造）。
  final V21Runner Function()? v21RunnerFactory;

  /// query 向量 LRU（省 query embedding 重复调用；条目 ~8KB）。v3 消费。
  final QueryVecLru _queryVecCache = QueryVecLru(32);

  // 语料不设进程长存缓存（#112）：本服务是长存单例，enrich 新增向量 /
  // 模型迁移清表 / 本地模式清库后，缓存语料会让新照片对 v3 永久不可见。
  // 与 v21 链（retrieval_v21 每轮 loadAll）同契约：每次搜索现载现用。

  /// 本地档 runner 缓存（档切换时失效重建）。
  ActiveMode? _runnerMode;
  LocalRetrievalRunner? _localRunner;

  /// v2.1 编排 runner（懒初始化，首次 v21 搜索时构造）。
  V21Runner? _v21Runner;

  /// 主入口。任何 API 层失败均不抛出——降级返回视觉序（P0 fail-open）。
  /// [mode]：'v21'（默认，v2.1 双通道链，retrieval_v21.dart，2026-09-23 回填）
  /// | 'v3'（簇折叠+代表窗验，P0 m2_retrieval mode='cluster'，保留回退）
  /// 或 'v2'（rerank 链，A/B 对照）。
  Future<SearchResult> search(String query,
      {String mode = 'v21',
      String? seatMode,
      List<TimeWindow>? extraTimeWindows}) async {
    // 1) M2 复合查询：时间限定词拆解（旅行词→B2 时间窗；年/月/去年…
    // → 日历窗）。场景词继续走语义链路；EXIF 过滤纯本地。
    final travels = db.eventDao.listTravels();
    final tw = parseTimeQuery(
      query,
      travelWindows: [
        for (final t in travels)
          TimeWindow(
            DateTime.fromMillisecondsSinceEpoch(t.startMs),
            DateTime.fromMillisecondsSinceEpoch(t.endMs),
            '旅行:${t.name}',
          ),
      ],
    );
    // 用户显式时间段（UI 选择器）与解析窗口合并（交集语义由 EXIF
    // 过滤的「命中任一窗口」承担——多窗口并集是自然预期）。
    var windows = tw.windows;
    if (extraTimeWindows != null && extraTimeWindows.isNotEmpty) {
      windows = [...?windows, ...extraTimeWindows];
    }
    // 0) 档分发：本地档→LocalRetrievalRunner，云端档→V21 链（零改动）。
    // P8：放在时间词解析之后——本地档结果同样过出口收口（活行过滤 + 时间窗），
    // 不再在窗口逻辑前早退。
    final activeMode = await ActiveModePrefs.current();
    if (activeMode == ActiveMode.local) {
      // 档切换或首次进入本地档→重建 runner（绑新 DB 实例）
      if (_localRunner == null || _runnerMode != activeMode) {
        final runner = await _buildLocalRunner();
        if (runner == null) {
          // 无工厂→降级空结果
          return SearchResult(
            query: query,
            verdict: 'no_result',
            items: const [],
            imagesSent: 0,
            cacheHits: 0,
            tier: 'vector_only',
            degraded: false,
            mode: 'local',
          );
        }
        _localRunner = runner;
        _runnerMode = activeMode;
      }
      final raw = await _localRunner!.run(query);
      return postProcessV21(raw, windows);
    }
    // 云端档：清理本地 runner 缓存（档切换失效）
    if (_runnerMode == ActiveMode.local) {
      _localRunner = null;
    }
    _runnerMode = activeMode;

    final hasTimeFilter = windows != null;
    final q = tw.sceneQuery.isEmpty && hasTimeFilter ? query : tw.sceneQuery;

    // v2.1 主链（2026-09-23 回填）：双通道排名+双链判定（retrieval_v21.dart）。
    // 不吃 qv（tongyi 词+？/flash 原文在链内自嵌）——置于 qv 计算前，
    // 免一次主 embedder 调用及其失败上抛。
    if (mode == 'v21') {
      _v21Runner ??= v21RunnerFactory != null
          ? v21RunnerFactory!()
          : V21Runner(
              db: db,
              tongyi: TongyiEmbeddingClient(),
              textEmb: TextEmbV3Client(
                  apiKey: _ocrEmbKey ?? AppConfig.defaultTextEmbKey),
            );
      final r = await _v21Runner!.run(q, mode: seatMode, timeWindows: windows);
      return postProcessV21(r, windows);
    }

    // v3 或非法 mode（含旧 'v2'）→ 走 v3。
    // query 向量（LRU 缓存；场景词向量——时间词无语义贡献）。
    Float32List qv;
    try {
      // #399：缓存键带嵌入模型名——模型/空间更换时旧空间向量不再被
      // 新空间 query 复用（键随 AppConfig 模型名走）。
      final key = '${AppConfig.tongyiModelName}|$q';
      qv = _queryVecCache.get(key) ?? await embedder.embedText(q);
      _queryVecCache.put(key, qv);
    } catch (e) {
      // embedding 挂 = 链路不可用，如实上抛（调用方 UI 提示重试）。
      rethrow;
    }
    return _searchV3(query, q, qv, timeWindows: windows);
  }

  /// 图搜图入口（T6 find_similar，2026-11-14）：以现成照片向量作 query
  /// 走 v21 打分路径——完整余弦 + dedup 单元折叠 + floor + 长图护栏
  /// （visual 空间），无判官/意图/文档性闸（无文本 query，参照图是
  /// 文档时应能找到同类文档）。检索链文件（retrieval_v21*.dart）零改动。
  /// [space]：'visual'=对 visual_vec 语料（tongyi 视觉空间）；'text'=对
  /// ocr_full_vec 语料（参照图缺视觉向量时的回退——文本向量对文本语料）。
  Future<SearchResult> searchByVector(Float32List qv,
      {String space = 'visual'}) async {
    final corpus = space == 'text'
        ? db.ocrFullVec.loadAll()
        : db.visualVec.loadAll();
    final floor = space == 'text' ? V21Params.textFloor : V21Params.visFloor;
    final skipMap = db.dedupMerge.loadSkipMap();
    final groups = <String, List<String>>{};
    skipMap.forEach((member, keep) => groups.putIfAbsent(keep, () => []).add(member));
    String unitOf(String pid) => skipMap[pid] ?? pid;

    // 单元折叠取最高余弦（v21 视觉通道同款；维度不符=异空间脏向量跳过）。
    final unit = <String, double>{};
    corpus.forEach((pid, v) {
      if (v.length != qv.length) return;
      final c = _cosFull(qv, v);
      final u = unitOf(pid);
      if (c > (unit[u] ?? -1)) unit[u] = c;
    });

    // 活行过滤（postProcessV21 同款）+ floor + 长图护栏；组展开同分。
    final metas = {for (final m in db.photoMeta.listAll()) m.id: m};
    final entries = unit.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final items = <SearchItem>[];
    for (final e in entries) {
      if (e.value < floor) break;
      final m = metas[e.key];
      if (m == null || m.deleted) continue;
      if (space == 'visual' && extremeAspect(m.width, m.height)) continue;
      items.add(SearchItem(photoId: e.key, score: e.value, source: 'similar'));
      for (final g in groups[e.key] ?? const <String>[]) {
        final gm = metas[g];
        if (gm == null || gm.deleted) continue;
        if (space == 'visual' && extremeAspect(gm.width, gm.height)) continue;
        items.add(SearchItem(photoId: g, score: e.value, source: 'group'));
      }
    }
    return SearchResult(
      query: '',
      verdict: items.isEmpty ? 'no_result' : 'ok',
      items: items,
      imagesSent: 0,
      cacheHits: 0,
      tier: 'vector_only',
      degraded: false,
      mode: space == 'text' ? 'similar:text' : 'similar',
    );
  }

  /// v21 出口收口（#57 存活过滤 + 时间窗后置）。v2.1 双通道池
  /// （visual_vec/ocr_full_vec/ocr_meta/dedup skipMap）不随软删清除，
  /// 派生行可在照片进回收站/墓碑后仍命中——出口统一按 photo_meta 活行
  /// （deleted=0）过滤，dedup 组展开成员（source='group'）同一门槛；
  /// 随后按时间窗收口（v3 阶段 6 同款）。全被过滤=如实 no_result。
  @visibleForTesting
  SearchResult postProcessV21(SearchResult r, List<TimeWindow>? windows) {
    final liveIds = {for (final m in db.photoMeta.listAll()) m.id};
    var items = [
      for (final it in r.items)
        if (liveIds.contains(it.photoId)) it,
    ];
    var verdict = r.verdict;
    var windowDropped = 0;
    if (items.isEmpty) {
      // 原空或活行过滤后全空：不带死 id 出口，如实 no_result。
      items = const [];
      verdict = 'no_result';
    } else if (windows != null) {
      final preWindow = items.length;
      items = [
        for (final it in items)
          if (inAnyWindow(
              db.photoMeta.findById(it.photoId)?.exifTime, windows))
            it,
      ];
      windowDropped = preWindow - items.length;
      verdict = items.isEmpty
          ? 'no_result'
          // 判官故障降级结果窗后仍存活：verdict 保持 degraded，不覆写 ok
          // （覆写会产生 verdict=ok+degraded=true 的矛盾字段，降级语义断链）。
          : (r.degraded ? 'degraded' : 'ok');
    }
    return SearchResult(
      query: r.query,
      verdict: verdict,
      items: items,
      imagesSent: r.imagesSent,
      cacheHits: r.cacheHits,
      tier: r.tier,
      degraded: r.degraded,
      mode: r.mode,
      cause: r.cause,
      windowDropped: windowDropped,
    );
  }

  /// 检索链 v18（P0 m2_retrieval.py v18 成熟版，2026-09-07 同步）:
  /// ①意图识别 → ②三路召回（视觉 doubao + OCR v3 + 标签 v3）→
  /// ③候选融合（图折叠单元 GRAPH_K / OCR 注入回填 / 标签注入）→
  /// ④窗口 VLM 验证（6图窗×2并发 / doc-vis 分流 / 学科复检 / 单图救援 /
  /// 兄弟注入 / 12 批上限）→ ⑤后处理终审（文本池救援→cos门→孤证双票→
  /// doc簇复核→行为strict→锚定终审）→ ⑥dedup 展开 → 时间窗过滤。
  ///
  /// 与 P0 的三处有意分歧（2026-09-07 拍板；第三条 2026-09-23 更新）：
  /// 判官失败 fail-open（不跟 P0 fail-closed）；窗批上限 12（P0 无上限）；
  /// doc 分流用 text_dominant+OCR≥60 字（契约§四，取代 modality proxy；
  /// P0 用 VLM 全库标注 doc_cls，为 GT 测试方便而非生产依赖）。
  Future<SearchResult> _searchV3(
      String rawQuery, String q, Float32List qv,
      {List<TimeWindow>? timeWindows}) async {
    final budget0 = budget;
    if (budget0 != null && budget0.exhausted) {
      return _vectorOnly(rawQuery, db.visualVec.topK(qv, 10), reason: 'budget');
    }

    // ---- 阶段①：意图识别（会话缓存）----
    var intentT = judge != null && (await _judgeIntentCached(q)) == 'textual';

    // ---- 阶段②：三路召回 ----
    // OCR v3 通道 query 向量（与块向量同空间；失败 null=停用该通道）。
    final ocrQv = await _embedOcrQuery(q);
    // v18 修复 T3：意图防误判——textual 但 OCR 通道空（v3 表未建/嵌入失败）
    // 时强制回 visual。否则「停车场」类实体场景词若被判 textual → 全链走
    // confirmText → OCR 里没有「停车场」文字 → 全否 → no_result。
    // 真机日志 [album-search] intent= 可验证。
    if (intentT && ocrQv == null) {
      // ignore: avoid_print
      debugPrint('[album-v18] intent guard: textual but OCR empty, force visual');
      intentT = false;
    }
    final cosOf = <String, double>{};
    // 语料逐次新载（#112）：enrich 新增/迁移重建/清库后立即可见。
    final corpus = db.visualVec.loadAll();
    for (final pid in corpus.keys) {
      cosOf[pid] = _cos(qv, corpus[pid]!);
    }
    final visOrder = cosOf.keys.toList()
      ..sort((a, b) => cosOf[b]!.compareTo(cosOf[a]!));

    // OCR 通道（v3 块向量，同 pid 块间 max）+ 池簇多样性。
    final ocrCos = <String, double>{};
    final tdOf = {
      for (final m in db.photoMeta.listAll()) m.id: m.textDominant,
    };
    final blocks3 = db.textBlockVec3.loadAll();
    if (ocrQv != null && blocks3.isNotEmpty) {
      for (final e in blocks3.values) {
        if (tdOf[e.$1] != true) continue; // 契约§四：非文字主导不进文本池（护存量噪声块）
        final c = _cos(ocrQv, e.$2);
        if (c > (ocrCos[e.$1] ?? -1.0)) ocrCos[e.$1] = c;
      }
    }
    final membership = db.clusterDao.loadMembership();
    final ocrTop = _ocrPoolDiverse(ocrCos, membership);

    // ---- 阶段③：图折叠单元构建 ----
    final skipMap = db.dedupMerge.loadSkipMap();
    final groupsByKeep = db.dedupMerge.loadGroupsByKeep();
    String unitOf(String pid) => skipMap[pid] ?? pid;

    final unitCos = <String, double>{};
    final unitMembers = <String, List<String>>{}; // keep → [keep, members...]
    var taken = 0;
    for (final pid in visOrder) {
      final u = unitOf(pid);
      if (unitCos.containsKey(u)) {
        if (pid != u) unitMembers[u]!.add(pid);
        continue;
      }
      unitCos[u] = cosOf[pid]!;
      unitMembers[u] = pid == u
          ? [pid, ...?groupsByKeep[u]]
          : [pid]; // 首见者是成员（keep 未入池）——组员后续并入
      taken++;
      if (taken >= AppConfig.graphK) break;
    }
    // v18 修复 T5：窗选图对齐 P0——不规整，unitMembers[u].first = 首见组员
    // （=组内 cos 最高者，可能是成员而非 keep）。P0 cand_imgs = unit_members2[u][0]
    // 即首见者；android 旧逻辑规整为 keep 在前，代表图不同 → 判官看的图不同 →
    // 边缘判定可翻转。「停车场」案例中组内 cos 最高者（首见组员）比 keep 更准。
    // （旧规整注释「keep 排前面语义更对」是 android 主观优化，与 P0 不符，移除。）

    final unitKind = <String, String>{};
    unitCos.forEach((u, _) =>
        unitKind[u] = (groupsByKeep[u]?.isNotEmpty ?? false) ? 'grp' : 'single');

    // OCR 注入：doc 意图 max(6,10)/视觉 6；doc 意图下已在池的 unit 回填 max。
    final ocrOpen = intentT ? AppConfig.ocrOpenKDoc : AppConfig.ocrOpenK;
    final ocrUnitCos = <String, double>{};
    final seen = Set<String>.from(unitCos.keys);
    for (final p in ocrTop.take(ocrOpen)) {
      final u = unitOf(p);
      if (seen.contains(u)) {
        if (intentT) {
          final vo = ocrCos[p] ?? 0.0;
          if (vo > (unitCos[u] ?? 0)) {
            unitCos[u] = vo;
            unitKind[u] = 'ocr';
          }
        }
        continue;
      }
      ocrUnitCos[u] = ocrCos[p] ?? 0.0;
      unitKind[u] = 'ocr';
      unitMembers.putIfAbsent(u, () => [u, ...?groupsByKeep[u]]);
      seen.add(u);
    }
    // 混排：doc=max(ocr,视觉)（双信源融合，头部回到视觉强证据）；
    // 视觉=ocr×0.45（模态尺度差防霸榜）。
    ocrUnitCos.forEach((u, oc) {
      final vs = cosOf[u] ?? 0.0;
      unitCos[u] = intentT ? math.max(oc, vs) : oc * AppConfig.ocrVisualMix;
    });

    var units = unitCos.keys.toList()
      ..sort((a, b) => unitCos[b]!.compareTo(unitCos[a]!));

    // ignore: avoid_print
    debugPrint('[album-v18] queue head count=${units.take(14).length} pool=${unitCos.length}');

    // ---- 阶段④：窗口 VLM 验证（v18：2 窗并发 × 6 图）----
    final verified = <(String, double)>[];
    var imagesSent = 0;
    var firstBatchAllFailed = true;
    final queue = <String>[...units];
    var pos = 0;
    final boomDone = <String>{};
    final ocrTextOf = _loadOcrTexts();

    for (var batch = 0;
        batch < AppConfig.windowBatchLimit && pos < queue.length;
        batch++) {
      final windows = <List<String>>[];
      for (var w = 0; w < AppConfig.windowBatchSize; w++) {
        if (pos >= queue.length) break;
        windows.add(queue.sublist(pos,
            math.min(pos + AppConfig.graphPlusN, queue.length)));
        pos += AppConfig.graphPlusN;
      }
      if (windows.isEmpty) break;

      final results = await Future.wait([
        for (final win in windows) _verifyWindow(
              q: q,
              window: win,
              unitCos: unitCos,
              unitMembers: unitMembers,
              docMode: intentT,
              ocrTextOf: ocrTextOf,
              budget: budget0,
              onSent: (n) => imagesSent += n,
            ),
      ]);

      var anyHit = false;
      final hitUnits = <String>[];
      var failedCalls = 0;
      var groupTruncated = 0;
      for (final r in results) {
        if (r.failed) failedCalls++;
        for (final u in r.hits) {
          anyHit = true;
          hitUnits.add(u);
          final c = unitCos[u]!;
          // 整组展开（2026-09-19 真机回归：组 723→722 视觉首见是组员，
          // unitMembers 只存单成员形态，keep 722 永远丢）——补 keep 与
          // 全组员。SO-dedupcap：每组候选上限 dedupGroupCap=20（单一
          // 连拍组可达数百成员，不设闸一次命中即灌穿 limit）；u=keep
          // 是集合首位 head-first 恒保留（回归硬前提=keep 不可丢，截断
          // 只切尾部），超限计数进 [album-v18] 行尾（不静默）。
          final members = <String>{u, ...?unitMembers[u], ...?groupsByKeep[u]};
          if (members.length > AppConfig.dedupGroupCap) {
            groupTruncated += members.length - AppConfig.dedupGroupCap;
          }
          for (final p in members.take(AppConfig.dedupGroupCap)) {
            verified.add((p, c));
          }
        }
      }
      if (batch == 0 && (failedCalls < results.length || anyHit)) {
        firstBatchAllFailed = false;
      }
      // ignore: avoid_print
      debugPrint('[album-v18] batch=$batch hitUnits=${hitUnits.join(',')} verified=${verified.length} failed=$failedCalls trunc=$groupTruncated');

      // 兄弟注入：命中 unit 的同簇兄弟插队（簇帮召回不帮判定）。
      var siblingInjected = 0;
      for (final hu in hitUnits) {
        final head = unitMembers[hu]?.isNotEmpty == true
            ? unitMembers[hu]!.first
            : hu;
        final sk = membership[head];
        if (sk == null || boomDone.contains(sk)) continue;
        boomDone.add(sk);
        final bros = db.clusterDao.memberIds(sk)
          ..sort((a, b) => (cosOf[b] ?? -1).compareTo(cosOf[a] ?? -1));
        final newUnits = <String>[];
        for (final bp in bros) {
          if (newUnits.length >= AppConfig.siblingCap) break;
          final bu = unitOf(bp);
          if (seen.contains(bu) || unitCos.containsKey(bu)) continue;
          seen.add(bu);
          unitCos[bu] = (unitCos[hu] ?? 0.2) - 0.001;
          unitKind[bu] = 'sib';
          unitMembers.putIfAbsent(bu, () => [bu, ...?groupsByKeep[bu]]);
          newUnits.add(bu);
        }
        if (newUnits.isNotEmpty) {
          // 尾窗不满时 pos 步进会冲过 queue.length（sublist 后固定
          // +graphPlusN 不 clamp）——插入位收口到队尾，兄弟仍进下轮
          // 窗验（真机「课程表」RangeError: 0..50: 54 即此处越界）。
          pos = math.min(pos, queue.length);
          queue.insertAll(pos, newUnits);
          siblingInjected += newUnits.length;
        }
      }

      if (!anyHit && failedCalls == results.length) break; // 全失败：停
      // v18 修复 T4：批循环终止对齐 P0 951 行——无命中且无兄弟注入才停。
      // 兄弟注入后即使本批全 no 也继续验（P0 语义：兄弟队列非空说明还有候选）。
      if (!anyHit && siblingInjected == 0) {
        // doc 意图文档池完整扫描（2026-09-20 422 回归）：无 OCR 文本的
        // 深位真目标在队列 25+ 位——视觉意图保持无命中即停（省图），
        // doc 意图扫到队列尽/批上限（windowBatchLimit 兜底）。
        if (!intentT) break;
      }
    }

    // 首批全失败：fail-open 降级 vector_only（2026-09-07 拍板，不跟 P0 fail-closed）。
    if (firstBatchAllFailed && verified.isEmpty) {
      return _vectorOnly(rawQuery, db.visualVec.topK(qv, 10),
          reason: 'judge_fail');
    }

    // ---- 阶段⑤：后处理终审 ----
    var kept = await _postProcess(
      q: q,
      verified: verified,
      unitCos: unitCos,
      unitMembers: unitMembers,
      unitKind: unitKind,
      docMode: intentT,
      ocrTop: ocrTop,
      ocrCos: ocrCos,
      cosOf: cosOf,
      membership: membership,
      ocrTextOf: ocrTextOf,
      budget: budget0,
      onSent: (n) => imagesSent += n,
    );

    // ---- 阶段⑥：时间窗过滤 + 组装 ----
    var eff = kept;
    if (timeWindows != null) {
      eff = [
        for (final (p, c) in kept)
          if (inAnyWindow(db.photoMeta.findById(p)?.exifTime, timeWindows)) (p, c),
      ];
    }
    eff.sort((a, b) => b.$2.compareTo(a.$2));
    final items = <SearchItem>[
      for (final (p, c) in eff)
        SearchItem(
          photoId: p,
          score: c,
          source: unitKind[skipMap.containsKey(p) ? skipMap[p]! : p] == 'grp'
              ? 'group'
              : 'single',
        ),
    ];
    return SearchResult(
      query: rawQuery,
      verdict: items.isEmpty ? 'no_result' : 'ok',
      items: items,
      imagesSent: imagesSent,
      cacheHits: 0,
      tier: 'v18',
      degraded: false,
      mode: 'v3',
    );
  }

  /// 意图判定会话缓存（P0 _QUERY_INTENT_CACHE 同构；按场景词 q 缓存）。
  final _intentCache = <String, String>{};
  Future<String> _judgeIntentCached(String q) async {
    final hit = _intentCache[q];
    if (hit != null) return hit;
    final ans = await judge!.judgeIntent(q);
    _intentCache[q] = ans;
    return ans;
  }
  /// OCR v3 通道 query 向量（LRU 缓存；失败 null=通道停用，fail-open）。
  /// 泄漏镜 L7（2026-11-10）：原为无界 Map，每条 1152 维 ≈4.6KB，长会话
  /// 多次搜索线性涨；换成同文件既有 QueryVecLru（容量与主链 32 对齐）。
  final _ocrQueryCache = QueryVecLru(32);
  TextEmbV3Client? _ocrEmbClient;
  Future<Float32List?> _embedOcrQuery(String q) async {
    if (db.textBlockVec3.countBlocks() == 0) return null;
    // #399：缓存键带嵌入模型名（同 _queryVecCache 口径）。
    final key = '${AppConfig.textEmbModel}|$q';
    final hit = _ocrQueryCache.get(key);
    if (hit != null) return hit;
    final ocrKey = _ocrEmbKey;
    if (ocrKey == null || ocrKey.isEmpty) return null;
    try {
      // 泄漏镜 L6：原每 query new 一个 TextEmbV3Client（内含独立
      // HttpClient/连接池）后即弃——enrich_client:119 记载的同款反模式
      // 曾致真机 OOM。提为字段复用，进程内单连接池。
      final v = await (_ocrEmbClient ??= TextEmbV3Client(apiKey: ocrKey)).embedOne(q);
      _ocrQueryCache.put(key, v);
      return v;
    } catch (_) {
      return null; // fail-open：OCR/标签通道缺位不阻塞视觉主链
    }
  }

  /// OCR 池簇多样性（P0 OCR_CLUS_CAP=4/FREE_HEAD=10）：前 10 席自由，
  /// 之后每簇最多 4 张——试卷 query 下 30+ 张志愿文档霸榜实证。
  List<String> _ocrPoolDiverse(
      Map<String, double> ocrCos, Map<String, String> membership) {
    final srt = ocrCos.keys.toList()
      ..sort((a, b) => ocrCos[b]!.compareTo(ocrCos[a]!));
    final clCnt = <String, int>{};
    final out = <String>[];
    for (final p in srt) {
      final sk = membership[p] ?? '?';
      if (out.length >= AppConfig.ocrFreeHead &&
          (clCnt[sk] ?? 0) >= AppConfig.ocrClusCap &&
          out.length < AppConfig.ocrTextTopK) {
        continue;
      }
      out.add(p);
      clCnt[sk] = (clCnt[sk] ?? 0) + 1;
      if (out.length >= AppConfig.ocrTextTopK) break;
    }
    return out;
  }

  /// 全库 OCR 文本（doc 窗验/图文双喂用；内存单例缓存）。
  ///
  /// 泄漏镜 L7（2026-11-10）：原为进程终生快照，reenrich 清空 ocr_meta 后
  /// 仍按旧文本判定直到重启——用户重跑识别后搜索仍命中的是清库前的文本。
  /// #249：戳从「有文本行数」升级为「行数+总字数」双元——行数相同但内容
  /// 改写的窗口（同库原地改文本）也重建快照，不再依赖「重跑必经清表」
  /// 的调用路径假设；listHasText 本就为取戳而查，总字数零额外查询。
  Map<String, String>? _ocrTextCache;
  int _ocrTextStamp = -1;
  Map<String, String> _loadOcrTexts() {
    final rows = db.ocrMeta.listHasText();
    final stamp = Object.hash(
        rows.length, rows.fold<int>(0, (a, r) => a + r.text.length));
    if (_ocrTextCache != null && stamp == _ocrTextStamp) return _ocrTextCache!;
    _ocrTextStamp = stamp;
    return _ocrTextCache = {
      for (final r in rows) r.photoId: r.text,
    };
  }

  /// 单窗验证（v18）：doc 意图=文本判+看图判+单图救援；视觉意图=
  /// modality 分流（场景图看图判 / 文档图文本判）+ 无文时单图救援。
  Future<({List<String> hits, bool failed})> _verifyWindow({
    required String q,
    required List<String> window,
    required Map<String, double> unitCos,
    required Map<String, List<String>> unitMembers,
    required bool docMode,
    required Map<String, String> ocrTextOf,
    required ImageBudget? budget,
    required void Function(int n) onSent,
  }) async {
    if (judge == null) return (hits: <String>[], failed: true);
    // 选图：doc 意图优先选 OCR≥15 字的成员作代表。
    String pick(String u) {
      if (!docMode) {
        final ms = unitMembers[u];
        return (ms == null || ms.isEmpty) ? u : ms.first;
      }
      final ms = unitMembers[u] ?? [u];
      for (final m in ms) {
        if ((ocrTextOf[m] ?? '').length >= 15) return m;
      }
      return ms.first;
    }

    final candImgs = [for (final u in window) pick(u)];
    // #247：预算门不只设在入口——整窗图量超剩余额度时直接跳窗不送
    // （隐私契约「每日最多 N 张」在循环内也成立）。
    if (budget != null && budget.remaining < candImgs.length) {
      return (hits: <String>[], failed: false);
    }
    final pidToB64 = <String, String>{};
    for (final p in candImgs) {
      final b = _readThumbB64(p);
      if (b == null) return (hits: <String>[], failed: true); // 缩略图缺失
      pidToB64[p] = b;
    }
    onSent(candImgs.length);
    budget?.consume(candImgs.length);

    var failed = false;

    Future<List<String>> doText(List<String> cands, {bool perItemRecheck = false}) async {
      final v = await judge!.confirmText(
          query: q,
          items: [for (final p in cands) (p, ocrTextOf[p])]);
      if (v.answer == null) {
        failed = true;
        return <String>[];
      }
      if (!v.isYes) return <String>[];
      var hitPids = [
        for (final n in v.hitIndexes)
          if (n >= 1 && n <= cands.length) cands[n - 1],
      ];
      // 学科词复检（P0 798-804）：学科 query 下逐条单判防同质窗连坐。
      if (perItemRecheck &&
          const ['英语', '语文', '数学', '物理', '化学', '生物', '历史', '地理', '政治', '古诗文', '文言', '诗词', '单词', '高数', '高等']
              .any((k) => q.contains(k))) {
        final rechecked = <String>[];
        for (final hp in hitPids) {
          final one = await judge!.confirmText(
              query: q, items: [(hp, ocrTextOf[hp])]);
          if (one.isYes) rechecked.add(hp);
        }
        hitPids = rechecked;
      }
      return hitPids;
    }

    // v18 对齐修复：OCR 喂入条件对齐 P0 841-843——形式类 query（梗图/表情包/
    // 头像/壁纸/聊天记录/截图）不筛长度喂候选 OCR（#355：喂入范围恒限候选
    // 键，不回传全库映射）；非形式类只喂候选中 OCR≥60 字的
    // 长文本（短文本噪声——路牌/招牌/游戏 UI 文字——不喂，判官拿噪声当
    // 「辅助证据」会放行边缘图，真机「停车场」kept=4 实证）。
    final formFeedQ = const [
      '梗图', '表情包', '头像', '壁纸', '聊天记录', '截图',
    ].any((k) => q.contains(k));
    // 码类 query（真机「二维码」团购券 1000000819 回归）：判据是视觉
    // 特征（码图案），OCR 文本（券面门店/价格）不能判定——码类下
    // screenshot 不落文本判，强制看图判（否则图上的码永不被看）。
    final qrQ = const ['二维码', '条形码', '收款码', '付款码', '小程序']
        .any((k) => q.contains(k));
    Map<String, String> ocrFeedOf(List<String> cands) {
      // #355：喂入范围恒限候选键——判官契约只按候选 pid 取值，全库地图
      // 跨出模块边界即潜在全库披露面（风控触发表）。
      if (formFeedQ) {
        return {
          for (final p in cands)
            if ((ocrTextOf[p] ?? '').isNotEmpty) p: ocrTextOf[p]!,
        };
      }
      final docFeed = <String, String>{};
      for (final p in cands) {
        final t = ocrTextOf[p] ?? '';
        if (t.length >= 60) docFeed[p] = t;
      }
      return docFeed;
    }

    Future<List<String>> doVis(List<String> cands,
        {Map<String, String>? ocrFeed}) async {
      final v = await judge!.confirmByPids(
          query: q, pids: cands, pidToImage: pidToB64,
          ocrTexts: ocrFeed ?? ocrFeedOf(cands));
      if (v.answer == null) {
        failed = true;
        return <String>[];
      }
      if (!v.isYes) return <String>[];
      return [
        for (final n in v.hitIndexes)
          if (n >= 1 && n <= cands.length) cands[n - 1],
      ];
    }

    // 命中图 → unit 映射上提（2026-09-20）：救援门槛按 unit 查分——
    // pick 返回组员 pid 时 unitCos[pid] 为 null → ?? 0 → 门槛静默失效。
    final unitOfImg = <String, String>{};
    for (var i = 0; i < window.length; i++) {
      unitOfImg[candImgs[i]] = window[i];
    }

    final hitImgs = <String>{};

    if (docMode) {
      final txtC = [
        for (final p in candImgs)
          if (!qrQ && (ocrTextOf[p] ?? '').length >= 15) p,
      ];
      final visC = [for (final p in candImgs) if (!txtC.contains(p)) p];
      if (qrQ) {
        // 码类：判据是视觉特征，整窗看图判（2026-09-19 修复保持）。
        if (visC.isNotEmpty) hitImgs.addAll(await doVis(visC));
      } else {
        if (txtC.isNotEmpty) {
          hitImgs.addAll(await doText(txtC, perItemRecheck: true));
        }
        // visC 头部 1 张常规看图判（2026-09-20 422 回归：无 OCR 文本的
        // 深位真目标是文档查询的合法答案且看图判是它唯一通道——整窗
        // doVis 放乱表格已收（晨批），头部单张既保真值生路又控图量；
        // 精简 prompt：完整 v5e 长条款稀释单图判定注意力（乱表格回归）。
        if (visC.isNotEmpty) {
          final h = visC.first; // candImgs 保持窗序（cos 降序）。
          final v = await judge!
              .confirmSlim(query: q, imagesBase64: [pidToB64[h]!]);
          if (v.isYes) hitImgs.add(h);
        }
        // 全否救援（文本头部 ≤2 张看图判；晨批语义保持）。
        if (hitImgs.isEmpty) {
          final pool = txtC.isNotEmpty ? txtC : visC;
          for (final h in pool.take(2)) {
            if ((unitCos[unitOfImg[h] ?? h] ?? 0) >= AppConfig.rescueCosMin) {
              final v =
                  await judge!.confirm(query: q, imagesBase64: [pidToB64[h]!]);
              if (v.isYes) hitImgs.add(h);
            }
          }
        }
      }
    } else {
      // modality+OCR≥60 字 proxy（2026-09-07 拍板，替代 P0 doc_cls）。
      final docC = <String>[];
      final scnC = <String>[];
      for (final p in candImgs) {
        final meta = db.photoMeta.findById(p);
        // formQ 下文档类候选不走文本判（2026-09-20 真机壁纸：796/797
        // 从"是否壁纸类文档"的不对口问法混入；壁纸/头像/表情包是视觉
        // 判定，与码类 qrQ 同模式）。
        final isDoc = isDocCandidate(
          qrQ: qrQ,
          formFeedQ: formFeedQ,
          textDominant: meta?.textDominant ?? false,
          ocrLen: (ocrTextOf[p] ?? '').length,
        );
        if (isDoc) {
          docC.add(p);
        } else {
          scnC.add(p);
        }
      }
      if (scnC.isNotEmpty) {
        hitImgs.addAll(await doVis(scnC));
      }
      if (docC.isNotEmpty) {
        hitImgs.addAll(await doText(docC));
      }
      if (hitImgs.isEmpty && scnC.isNotEmpty) {
        // v18 对齐修复：救援调用喂 OCR（P0 851 plus_confirm(..., ocr_texts=ocr_map)）。
        final h = scnC.first;
        if ((unitCos[unitOfImg[h] ?? h] ?? 0) >= AppConfig.rescueCosMin) {
          final v = await judge!.confirmByPids(
              query: q, pids: [h], pidToImage: pidToB64,
              ocrTexts: ocrFeedOf([h]));
          if (v.isYes) hitImgs.add(h);
        }
      }
    }

    final hitsUnits = <String>[];
    for (final h in hitImgs) {
      final u = unitOfImg[h];
      if (u != null && !hitsUnits.contains(u)) hitsUnits.add(u);
    }
    return (hits: hitsUnits, failed: failed);
  }

  /// 后处理终审（P0 _post_process_graph 六层，2026-09-05/06）。
  Future<List<(String, double)>> _postProcess({
    required String q,
    required List<(String, double)> verified,
    required Map<String, double> unitCos,
    required Map<String, List<String>> unitMembers,
    required Map<String, String> unitKind,
    required bool docMode,
    required List<String> ocrTop,
    required Map<String, double> ocrCos,
    required Map<String, double> cosOf,
    required Map<String, String> membership,
    required Map<String, String> ocrTextOf,
    required ImageBudget? budget,
    required void Function(int n) onSent,
  }) async {
    var kept = List<(String, double)>.from(verified);

    // #247/#293：后处理层的每张出端图与窗验同权——先过预算门再计费上报
    // （原实现 budget/onSent 形参收而不用：送图不计数、超限不拦）。
    // 预算耗尽时跳过送图：救援类按「未触发」处理（fail-open 保留现状），
    // 复核类按无图通行（与缩略图缺失同语义），不再继续烧额度。
    bool budgetOk() => budget == null || budget.remaining > 0;
    void charge(int n) {
      budget?.consume(n);
      onSent(n);
    }

    // 1) 文本池顶救援：doc 意图空 kept 时 OCR 池顶双判。
    if (docMode && kept.isEmpty && ocrTop.isNotEmpty && judge != null) {
      for (final tp in ocrTop.take(3)) {
        if ((ocrTextOf[tp] ?? '').length < 15) continue;
        final tc0 = ocrCos[tp] ?? 0.0;
        if (tc0 >= AppConfig.textRescueCos) {
          kept = [(tp, cosOf[tp] ?? 0.0)];
          break;
        }
        final r1 = await judge!.confirmText(
            query: q, items: [(tp, ocrTextOf[tp])]);
        if (r1.isYes) {
          final r2 = await judge!.confirmText(
              query: q, items: [(tp, ocrTextOf[tp])]);
          if (r2.isYes) {
            kept = [(tp, cosOf[tp] ?? 0.0)];
            break;
          }
        }
      }
    }

    // ignore: avoid_print
    debugPrint('[album-v18] post:in kept=$kept.length');
    // 2) 小 kept cos 门（头部豁免版）：kept≤2 且最高 cos<0.30 = 陷阱
    //    孤证形态；kmax 救援 = strict 图甄别通过则保留。
    final formQ = const ['表情包', '梗图', '沙雕', '壁纸', '插画', '头像']
        .any((k) => q.contains(k));
    final hasOcrKept = kept.any((e) => unitKind[e.$1] == 'ocr');
    if (!hasOcrKept && !formQ &&
        kept.isNotEmpty && kept.length <= 2) {
      final kmax = kept
          .map((e) => e.$2)
          .reduce((a, b) => a > b ? a : b);
      if (kmax < AppConfig.smallKeepHead && judge != null && budgetOk()) {
        final pid = kept.first.$1;
        final b = _readThumbB64(pid);
        // v18 修复 T6：kmax 救援双票（P0 1002 行 strict_recheck_pic 调两次，
        // 双 pass 才保留）。android 旧逻辑只调一次——边缘判定抖动更大。
        // #247/#293：每票送图先过预算门再计费。
        var rescued = false;
        if (b != null && budgetOk()) {
          charge(1);
          rescued = await judge!.strictRecheck(query: q, imageBase64: b);
        }
        if (rescued && b != null && budgetOk()) {
          charge(1);
          rescued = await judge!.strictRecheck(query: q, imageBase64: b);
        }
        if (!rescued) kept = <(String, double)>[];
      }
    }

    // ignore: avoid_print
    debugPrint('[album-v18] post:cosGate kept=$kept.length');
    // 3) 孤证严格甄别（双票制）：kept≤2 且非 doc/形式类 → 第一轮全并行,
    //    drop 者二审（双票逃生）。
    final abstractQ2 = const [
      '表情包', '梗图', '沙雕', '壁纸', '插画', '头像',
      '截图', '录屏', '屏幕', '界面', '聊天记录', '聊天', '对话框',
      '二维码', '条形码', '收款码', '付款码', '小程序',
    ].any((k) => q.contains(k));
    if (!docMode && !abstractQ2 &&
        kept.isNotEmpty && kept.length <= 2 && judge != null) {
      final round1 = <String, bool>{};
      await Future.wait([
        for (final (pp, _) in kept)
          Future(() async {
            // #247/#293：预算耗尽按无图通行（不再送图）；送图计费。
            if (!budgetOk()) {
              round1[pp] = true;
              return;
            }
            final b = _readThumbB64(pp);
            if (b != null) charge(1);
            round1[pp] = b == null ||
                await judge!.strictRecheck(query: q, imageBase64: b);
          }),
      ]);
      final passed = <(String, double)>[];
      for (final (pp, s) in kept) {
        if (round1[pp] == true) {
          passed.add((pp, s));
        } else {
          final b = budgetOk() ? _readThumbB64(pp) : null;
          if (b != null) charge(1);
          final second = b == null ||
              await judge!.strictRecheck(query: q, imageBase64: b);
          if (second) passed.add((pp, s)); // 双票逃生
        }
      }
      kept = passed;
    }

    // ignore: avoid_print
    debugPrint('[album-v18] post:orphan kept=$kept.length');

    // 3.5) 多果 strict 抽审（android 专属兜底，P0 无此层——真机「停车场」实证：
    //      android 判官窗验口径比 P0 宽（kept=4 全过锚定），P0 靠孤证层
    //      kept<=2 收敛，android kept>2 时无任何 strict 层兜底）。
    //      规则：非 doc、非形式类、kept>2 时，对 kept[1:] 逐张 strict 单判，
    //      drop 者二审双票逃生（与孤证层同款双票，防 strict 误杀真值）。
    //      头部 kept[0] 豁免（最高 cos 已被窗验+判官双认）。
    if (!docMode && !abstractQ2 &&
        kept.length > 2 && judge != null) {
      final head = kept.first;
      final rest = kept.sublist(1);
      final round1m = <String, bool>{};
      await Future.wait([
        for (final (pp, _) in rest)
          Future(() async {
            // #247/#293：预算耗尽按无图通行；送图计费。
            if (!budgetOk()) {
              round1m[pp] = true;
              return;
            }
            final b = _readThumbB64(pp);
            if (b != null) charge(1);
            round1m[pp] = b == null ||
                await judge!.strictRecheck(query: q, imageBase64: b);
          }),
      ]);
      final passedM = <(String, double)>[head];
      for (final (pp, s) in rest) {
        if (round1m[pp] == true) {
          passedM.add((pp, s));
        } else {
          final b = budgetOk() ? _readThumbB64(pp) : null;
          if (b != null) charge(1);
          final second = b == null ||
              await judge!.strictRecheck(query: q, imageBase64: b);
          if (second) passedM.add((pp, s)); // 双票逃生
        }
      }
      kept = passedM;
      // ignore: avoid_print
      debugPrint('[album-v18] post:multiStrict kept=$kept.length');
    }
    // 4) doc 簇级复核：多簇 kept 时每簇 top2 复核，全否簇剔除。
    if (docMode && kept.length > 1 && judge != null) {
      final byCluster = <String, List<(String, double)>>{};
      for (final e in kept) {
        byCluster
            .putIfAbsent(membership[e.$1] ?? '?', () => [])
            .add(e);
      }
      if (byCluster.length > 1) {
        final keepSks = <String>{};
        for (final e in byCluster.entries) {
          final reps2 = [
            ...e.value..sort((a, b) => b.$2.compareTo(a.$2)),
          ].take(2);
          var ok = false;
          var asked = 0; // 实际送判的代表数
          for (final rp in reps2) {
            final t = ocrTextOf[rp.$1];
            if (t == null || t.isEmpty) continue;
            asked++;
            final a3 = await judge!.confirmText(
                query: q, items: [(rp.$1, t)]);
            if (a3.isYes) {
              ok = true;
              break;
            }
          }
          // 全代表无 OCR 文本（真机 422：document 无 ocr 行，窗验看图判
          // 已命中）——无否证材料，跳过复核保留（原判 false 整簇错杀）。
          if (ok || asked == 0) keepSks.add(e.key);
        }
        kept = [
          for (final e in kept)
            if (keepSks.contains(membership[e.$1] ?? '?')) e,
        ];
      }
    }

    // 5) 行为类 strict 单图终审。
    final actQ2 = const [
      '排队', '等车', '候车', '集合', '奔跑', '跑步', '跳舞', '拍照', '合影', '举手',
    ].any((k) => q.contains(k));
    if (kept.length > 1 && !docMode && actQ2 && judge != null) {
      final passed3 = <(String, double)>[];
      for (final (pp, s) in kept) {
        // #247/#293：预算耗尽按无图通行；送图计费。
        final b = budgetOk() ? _readThumbB64(pp) : null;
        if (b != null) charge(1);
        if (b == null) {
          passed3.add((pp, s));
          continue;
        }
        final v = await judge!.confirm(
            query: q, imagesBase64: [b], strict: true);
        if (v.isYes) passed3.add((pp, s));
      }
      kept = passed3;
    }

    // 6) 锚定终审（二票制换锚复审；android 修 P0 自锚缺陷：anchor==pp 跳过该票）。
    if (kept.length > 1 && !docMode && !actQ2 && judge != null) {
      kept.sort((a, b) => b.$2.compareTo(a.$2));
      final headS = kept.first.$2;
      final review = kept.length <= AppConfig.anchorReviewMax
          ? kept.sublist(1)
          : [
              for (final e in kept.sublist(1))
                if (headS - e.$2 > 0.06) e,
            ];
      final anchors = <String>[
        kept.first.$1,
        if (kept.length > 1) kept[1].$1,
      ];
      final passed = <(String, double)>[kept.first];
      for (final e in review) {
        final pp = e.$1;
        final b = _readThumbB64(pp);
        var ok = false;
        if (b != null) {
          for (final anc in anchors) {
            if (anc == pp) {
              ok = true; // 自锚（P0 len==2 缺陷）：跳过该票视为过
              break;
            }
            final ab = _readThumbB64(anc);
            if (ab == null) continue;
            // v18 修复：锚定审用 strict 口径（android 判官窗验口径比 P0 宽——
            // 真机「停车场」实证 kept=4 全过普通锚定；strict 下「沾边不算」
            // 收敛假阳性，头部命中 idx=2 硬条件不变）。
            final v = await judge!.confirm(
                query: q, imagesBase64: [ab, b], strict: true);
            if (v.isYes && v.hitIndexes.contains(2)) {
              ok = true;
              break;
            }
          }
        } else {
          ok = true; // 图缺失：保守保留
        }
        if (ok) passed.add(e);
      }
      passed.addAll([
        for (final e in kept.sublist(1))
          if (!review.contains(e)) e,
      ]);
      kept = passed;
    }

    kept.sort((a, b) => b.$2.compareTo(a.$2));
    // ignore: avoid_print
    debugPrint('[album-v18] post:final kept=${kept.map((e) => '${e.$1}:${e.$2.toStringAsFixed(3)}').join(' ')}');
    return kept;
  }

  String? _readThumbB64(String photoId) {
    final tp = db.photoMeta.findById(photoId)?.thumbPath;
    if (tp == null || !File(tp).existsSync()) return null;
    return base64Encode(File(tp).readAsBytesSync());
  }

  SearchResult _vectorOnly(String query, List<VecHit> visHits, {String reason = 'degrade'}) {
    final items = [
      for (final h in visHits.take(10))
        SearchItem(photoId: h.photoId, score: h.score, source: 'vis'),
    ];
    debugPrint('[album-search] 向量降级 reason=$reason candidates=${items.length}');
    return SearchResult(
      query: query, verdict: items.isEmpty ? 'no_result' : 'degraded', items: items,
      imagesSent: 0, cacheHits: 0, tier: 'vector_only', degraded: true,
      mode: 'v3', cause: reason,
    );
  }

  /// 构建本地档 runner（生产路径：工厂注入；测试路径：mock 工厂）。
  /// 工厂为 null 时返 null，调用方降级处理。
  Future<LocalRetrievalRunner?> _buildLocalRunner() async {
    final factory = localRunnerFactory;
    if (factory != null) return factory();
    // 无工厂→返 null，search() 会降级返 no_result
    return null;
  }
}

double _cos(Float32List a, Float32List b) {
  // ponytail: v3 遗留点积；生产排序走 retrieval_v21.cos（完整余弦）。
  // 保留原因：v3 是回退路径（mode='v3' 或非法值），消费点 L236/L250/L321
  // 用于视觉/OCR/标签三路召回的粗排——点积与余弦序一致的前提是向量已归一化。
  // v21 默认链已用完整余弦（retrieval_v21.dart L52-64），v3 仅在显式切换时触发。
  // 维度防护（2026-09-29 审计批）：与 retrieval_v21._cos 同口径——
  // 混空间/换模中途的脏向量截断计算而非 RangeError 崩搜索。
  final n = a.length < b.length ? a.length : b.length;
  var s = 0.0;
  for (var i = 0; i < n; i++) {
    s += a[i] * b[i];
  }
  return s;
}

/// 完整余弦（v21 双通道同款公式，retrieval_v21.dart cos）——图搜图
/// query 向量未预归一化，须除模；零向量由 +1e-9 防除零。
double _cosFull(Float32List a, Float32List b) {
  final n = a.length < b.length ? a.length : b.length;
  var s = 0.0;
  var na = 0.0;
  var nb = 0.0;
  for (var i = 0; i < n; i++) {
    s += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  return s / (math.sqrt(na) * math.sqrt(nb) + 1e-9);
}

/// doc-vis 分流（契约§四，2026-09-23）：text_dominant 替代 modality≠photo
/// proxy——modality 三义混载时噪声图（密度短路误判 screenshot）混进纯
/// 文字判，判官看不到图只能对噪声文本判。≥60 字辅助门保留（短文本
/// 屏摄仍走看图判）；码类/壁纸类分流不变。
bool isDocCandidate({
  required bool qrQ,
  required bool formFeedQ,
  required bool textDominant,
  required int ocrLen,
}) =>
    !qrQ && !formFeedQ && textDominant && ocrLen >= 60;

/// 简易 LRU（query 向量缓存用；LinkedHashMap access-order 实现）。
class QueryVecLru {
  QueryVecLru(this.capacity);

  final int capacity;
  final LinkedHashMap<String, Float32List> _m = LinkedHashMap();

  Float32List? get(String k) {
    final v = _m.remove(k);
    if (v != null) _m[k] = v;
    return v;
  }

  void put(String k, Float32List v) {
    _m.remove(k);
    _m[k] = v;
    while (_m.length > capacity) {
      _m.remove(_m.keys.first);
    }
  }
}
