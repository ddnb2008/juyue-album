/// v2.1 检索编排层（search_lab retrieval_sim.py 移植, 2026-09-23）。
/// 链路: 意图打分(3.8,+码标注) → 双通道排名(tongyi 词+？ × visual_vec |
/// 标准版原文（2026-09-27 由 flash 切换） × ocr_full_vec) → 切池24保底4 → 非码 query 视觉闸剔文档性
/// 单元 → 双链判定(text1 逐张 3.5+乱码闸 | v5e 窗判 3.5, 码类 3.8)
/// → 命中率≥0.25 链席位×1.5 扩容一轮 → dedup 组展开。判官并发 conc=4。
/// 双 query 嵌入先于意图打分在途（2026-11-14：判官 RTT 期间嵌入并行，
/// 两段串行 RTT 并一段；query 向量 LRU 缓存，重复搜索零嵌入）。
/// 时间窗前置（2026-11-14 S4）：有窗时语料先按 EXIF 窗内收口再折叠排名，
/// 真目标不被窗外照片挤出候选池；出口 postProcessV21 窗过滤保留兜底。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'dart:math' as math;
import 'dart:convert' show base64Encode;

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../data/embedding/text_emb_v3.dart';
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/llm/no_result_judge.dart';
import 'search_service.dart' show QueryVecLru, SearchItem, SearchResult;
import 'time_query.dart' show TimeWindow, inAnyWindow;
import 'retrieval_v21_logic.dart';

class V21Runner {
  V21Runner({
    required this.db,
    required this.tongyi,
    required this.textEmb,
    NoResultJudge? intentJudge,
    NoResultJudge? mainJudge,
  })  : judgeIntent = intentJudge ??
            NoResultJudge(
                apiKey: AppConfig.defaultJudgeKey, model: 'qwen3.8-flash'),
        judgeMain = mainJudge ??
            NoResultJudge(
                apiKey: AppConfig.defaultJudgeKey, model: 'qwen3.5-flash');

  final AppDatabase db;
  final TongyiEmbeddingClient tongyi;
  final TextEmbV3Client textEmb;
  final NoResultJudge judgeIntent; // 意图 + 码类视觉（3.8）
  final NoResultJudge judgeMain; // text1 + 常规 v5e（3.5）

  /// query 向量 LRU（省重复搜索嵌入调用；条目 ~4.6KB，容量与 v3 主链
  /// 32 对齐）。双通道各一只；V21Runner 由 SearchService 懒构造长存，
  /// 缓存随进程存活期跨 search() 生效。
  final QueryVecLru _visQvCache = QueryVecLru(32);
  final QueryVecLru _txtQvCache = QueryVecLru(32);

  /// [timeWindows] 非空时语料在折叠/排名前先按 EXIF 窗内前置收口（S4，
  /// 2026-11-14）：「上个月的X」的真目标不能被窗外照片按余弦挤出判官候选
  /// 池（原窗过滤只在出口 postProcessV21，池已裁完为时已晚）。照片级过滤
  /// 后从幸存者折叠 dedup 单元，纯本地零网络；出口窗过滤保留（dedup 组
  /// 展开成员级收口仍需，且窗判代表=单元键不受前置影响）。
  Future<SearchResult> run(String query,
      {String? mode, List<TimeWindow>? timeWindows}) async {
    final t0 = DateTime.now();
    var judged = 0; // 实际发出的判官调用次数（意图+文本判+视觉窗判，失败也计）
    // ① 双 query 嵌入先行在途（词+？/原文互不依赖，与意图打分亦互不依赖
    // ——仅池裁剪用打分）：判官 RTT 期间嵌入并行跑，两段串行 RTT 并一段；
    // LRU 命中则零网络。ignore() 只为判官先败时不留未处理异步错误，成功
    // 路径下方照常 await——嵌入失败仍如实上抛。
    final qvVisF = _qvVisCached(query);
    final qvTxtF = _qvTxtCached(query);
    qvVisF.ignore();
    qvTxtF.ignore();
    // ② 意图
    // P6-TIMING（仅调试包，见下方 head ms 日志）：intent=意图判官 RTT；
    // embed=向量表落盘后等 query 嵌入的剩余等待；load=DB 加载累计（两张
    // 向量表 + 下方元数据/OCR/去重三表，中间的嵌入等待不计入）。
    final intentClock = Stopwatch()..start();
    judged++;
    final (score, isCode) = await judgeIntent.judgeIntentScore(query);
    intentClock.stop();
    final p = score / 100.0;
    final seats = seatPlan(p, mode);

    // ③ 双通道排名（并发）
    final loadClock = Stopwatch()..start();
    final visVecs = db.visualVec.loadAll();
    final txtVecs = db.ocrFullVec.loadAll();
    loadClock.stop();
    final embedClock = Stopwatch()..start();
    final qvVis = await qvVisF;
    final qvTxt = await qvTxtF;
    embedClock.stop();
    double cos(Float32List a, Float32List b) {
      final n = math.min(a.length, b.length);
      assert(n == a.length && n == b.length,
          '[v21] cos 维度不匹配: a=${a.length} b=${b.length} 取n=$n（fail-open）');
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

    loadClock.start();
    final metas = {for (final m in db.photoMeta.listAll()) m.id: m};
    final ocrText = {for (final r in db.ocrMeta.listAll()) r.photoId: r.text};
    final skipMap = db.dedupMerge.loadSkipMap();
    loadClock.stop();
    if (kDebugMode) {
      debugPrint(
          '[album-v21] head ms intent=${intentClock.elapsedMilliseconds} '
          'embed=${embedClock.elapsedMilliseconds} load=${loadClock.elapsedMilliseconds}');
    }
    String unitOf(String pid) => skipMap[pid] ?? pid;
    final groups = <String, List<String>>{};
    skipMap.forEach((member, keep) => groups.putIfAbsent(keep, () => []).add(member));

    // 时间窗前置（S4）：仅过滤两张向量表（池的原料），metas/ocrText 保持
    // 全量——单元键（dedup keep）可能窗外而成员窗内，折叠代表仍需其缩略
    // 图/元数据；成员级收口由出口 postProcessV21 承担。
    if (timeWindows != null) {
      final inWin = {
        for (final m in metas.values)
          if (inAnyWindow(m.exifTime, timeWindows)) m.id,
      };
      visVecs.removeWhere((pid, _) => !inWin.contains(pid));
      txtVecs.removeWhere((pid, _) => !inWin.contains(pid));
    }

    // 预计算每个 unit 的 maxOcrLen（避免 O(n×m) 重复遍历）
    final maxOcrLenMap = <String, int>{};
    for (final u in {...groups.keys, ...groups.values.expand((l) => l)}) {
      var mx = (ocrText[u] ?? '').length;
      for (final m in groups[u] ?? const <String>[]) {
        mx = math.max(mx, (ocrText[m] ?? '').length);
      }
      maxOcrLenMap[u] = mx;
    }

    // 视觉通道: 折叠 unit 取最高分 + 长图护栏 + floor + 非码闸
    final visUnit = <String, double>{};
    visVecs.forEach((pid, v) {
      final c = cos(qvVis, v);
      final u = unitOf(pid);
      if (c > (visUnit[u] ?? -1)) visUnit[u] = c;
    });
    final visSorted = <MapEntry<String, double>>[];
    final visAll = visUnit.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    for (final e in visAll) {
      final m = metas[e.key];
      if (extremeAspect(m?.width, m?.height)) continue;
      if (e.value < V21Params.visFloor) continue;
      if (!isCode &&
          docJunk(
              modality: m?.modality.name, maxOcrLen: maxOcrLenMap[e.key] ?? 0)) {
        continue;
      }
      visSorted.add(e);
    }
    // 文本通道: 折叠 + floor
    final txtUnit = <String, double>{};
    txtVecs.forEach((pid, v) {
      final c = cos(qvTxt, v);
      final u = unitOf(pid);
      if (c > (txtUnit[u] ?? -1)) txtUnit[u] = c;
    });
    final txtSorted = txtUnit.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    txtSorted.removeWhere((e) => e.value < V21Params.textFloor);

    final textPool = [for (final e in txtSorted.take(seats.textSeats)) e.key];
    final visPool = [for (final e in visSorted.take(seats.visSeats)) e.key];
    final cosOf = <String, double>{};
    for (final e in txtSorted) {
      cosOf[e.key] = math.max(cosOf[e.key] ?? 0, e.value);
    }
    for (final e in visSorted) {
      cosOf[e.key] = math.max(cosOf[e.key] ?? 0, e.value);
    }

    // ④ 判定
    // answer==null=判官调用失败（网络等）≠真否决（answer=='no'）——v3 先例
    // （search_service 首批全失败 fail-open）：失败时保留未验证候选，结果
    // 标 degraded=true/cause='judge_fail'，不冒称「没找到」。
    var judgeFailed = false;
    // #246：缩略图读取 try/catch——existsSync 与 readAsBytesSync 之间的
    // 竞态（媒体库 GC/卸载/权限回收）不炸整链，按缺图降级（调用方已把
    // null 当「图缺席」处理）。
    String? thumbB64(String pid) {
      final tp = metas[pid]?.thumbPath;
      if (tp == null) return null;
      try {
        final f = File(tp);
        if (!f.existsSync()) return null;
        return base64Encode(f.readAsBytesSync());
      } catch (_) {
        return null;
      }
    }

    Future<String?> judgeTextOne(String u) async {
      final members = [u, ...?groups[u]];
      final valid = members
          .where((m) => !isGarbageOcr(ocrText[m]))
          .toList();
      if (valid.isEmpty) return null;
      String rep = valid[0];
      for (final m in valid) {
        if ((ocrText[m] ?? '').length > (ocrText[rep] ?? '').length) rep = m;
      }
      final text = (ocrText[rep] ?? '');
      judged++;
      final v = await judgeMain.confirmText(
          query: query, items: [(rep, text.substring(0, math.min(300, text.length)))]);
      if (v.answer == null) {
        judgeFailed = true;
        return u; // 判官故障：候选未验证，保留（v3 fail-open 先例）
      }
      if (!v.isYes) return null;
      return u;
    }

    Future<List<String>> judgeVisWindows(List<String> units) async {
      // 窗级并发（conc 批）——串行版 7 窗 × 1-2s 是真机耗时大头
      // （2026-09-25 提速实测口径同 search_lab 并发版）
      final windows = <List<String>>[];
      for (var i = 0; i < units.length; i += V21Params.windowN) {
        windows.add(units.sublist(
            i, math.min(i + V21Params.windowN, units.length)));
      }

      Future<List<String>> oneWin(List<String> w) async {
        final imgs = <String>[];
        final b64s = <String>[];
        for (final u in w) {
          final b = thumbB64(u);
          if (b != null) {
            imgs.add(u);
            b64s.add(b); // 单次读取复用（原两次 thumbB64 调用间竞态会踩 `!`）
          }
        }
        if (imgs.isEmpty) return const [];
        // 码类视觉判定走 3.8（judgeIntent 实例）——3.5 窗判码图 50% 抖动实证
        final j = isCode ? judgeIntent : judgeMain;
        judged++;
        final v = await j.confirm(query: query, imagesBase64: b64s);
        if (v.answer == null) {
          judgeFailed = true;
          return imgs; // 判官故障：窗内候选未验证（序号不可知），整窗保留
        }
        if (!v.isYes) return const [];
        return [
          for (final n in v.hitIndexes)
            if (n >= 1 && n <= imgs.length) imgs[n - 1],
        ];
      }

      final out = <String>[];
      for (var i = 0; i < windows.length; i += V21Params.conc) {
        final batch = windows.sublist(
            i, math.min(i + V21Params.conc, windows.length));
        final rs = await Future.wait([for (final w in batch) oneWin(w)]);
        for (final r in rs) {
          out.addAll(r);
        }
      }
      return out;
    }

    // 并发分批（conc=4）
    Future<List<String>> runConcurrent(
        List<String> units, Future<String?> Function(String) one) async {
      final hits = <String>[];
      for (var i = 0; i < units.length; i += V21Params.conc) {
        final batch = units.sublist(
            i, math.min(i + V21Params.conc, units.length));
        final rs = await Future.wait([for (final u in batch) one(u)]);
        hits.addAll([for (final r in rs) ?r]);
      }
      return hits;
    }

    // 双链并行（2026-09-25 提速：text1/窗判互不依赖, 串行版白等一半时间）
    final tFut = runConcurrent(textPool, judgeTextOne);
    final vFut = judgeVisWindows(visPool);
    final tHits = await tFut;
    final vHits = await vFut;
    final hitUnits = {...tHits, ...vHits};

    // ⑤ 扩容（命中率 ≥ expandThr 的链席位 ×1.5 补判一轮）
    if (textPool.isNotEmpty &&
        tHits.length / math.max(1, textPool.length) >= V21Params.expandThr) {
      final want = (math.max(textPool.length, seats.textSeats) * 1.5).round();
      final extra = [
        for (final e in txtSorted.skip(textPool.length).take(want - textPool.length))
          if (!hitUnits.contains(e.key)) e.key,
      ];
      if (extra.isNotEmpty) {
        hitUnits.addAll(await runConcurrent(extra, judgeTextOne));
      }
    }
    if (vHits.isNotEmpty &&
        vHits.length / math.max(1, visPool.length) >= V21Params.expandThr) {
      final want = (math.max(visPool.length, seats.visSeats) * 1.5).round();
      final extra = [
        for (final e in visSorted.skip(visPool.length).take(want - visPool.length))
          if (!hitUnits.contains(e.key)) e.key,
      ];
      if (extra.isNotEmpty) {
        hitUnits.addAll(await judgeVisWindows(extra));
      }
    }

    // ⑥ 组展开 → SearchItem
    final items = <SearchItem>[];
    for (final u in hitUnits) {
      final c = cosOf[u] ?? 0.2;
      items.add(SearchItem(photoId: u, score: c, source: 'v21'));
      for (final m in groups[u] ?? const <String>[]) {
        items.add(SearchItem(photoId: m, score: c, source: 'group'));
      }
    }
    items.sort((a, b) => b.score.compareTo(a.score));
    // ignore: avoid_print
    debugPrint('[album-v21] query_len=${query.length} intent=$score isCode=${isCode ? '+' : '-'} '
        'pool=${textPool.length}t/${visPool.length}v hits=${hitUnits.length} '
        'kept=${items.length} ${DateTime.now().difference(t0).inSeconds}s '
        'judged=$judged');
    return SearchResult(
      query: query,
      verdict: items.isEmpty
          ? 'no_result'
          : (judgeFailed ? 'degraded' : 'ok'),
      items: items,
      imagesSent: visPool.length + textPool.length,
      cacheHits: 0,
      tier: 'tier1',
      degraded: judgeFailed,
      mode: 'v21',
      cause: judgeFailed ? 'judge_fail' : null,
    );
  }

  /// 视觉通道 query 向量（词+？锁死口径）。
  /// #399 同款：缓存键带嵌入模型名——换模/换空间后旧空间向量不复用。
  Future<Float32List> _qvVisCached(String query) {
    final key = '${AppConfig.tongyiModelName}|$query？';
    final hit = _visQvCache.get(key);
    if (hit != null) return Future.value(hit);
    return tongyi.embedText('$query？').then((v) {
      _visQvCache.put(key, v);
      return v;
    });
  }

  /// 文本通道 query 向量（原文口径）。
  Future<Float32List> _qvTxtCached(String query) {
    final key = '${AppConfig.textEmbModel}|$query';
    final hit = _txtQvCache.get(key);
    if (hit != null) return Future.value(hit);
    return textEmb.embedOne(query).then((v) {
      _txtQvCache.put(key, v);
      return v;
    });
  }
}
