/// 四级命名服务（簇链移植一期，P0 name_by_tags.py 移植）。
///
/// 四级分流（判据全部 P0 实测校准）：
/// - L1 单张簇（n==1）：tag top5 + OCR 前 20 字 → LLM
/// - L2 OCR 簇（density 中位 ≥ 4.5%）：OCR 前 600 字 → LLM
/// - L3 实物簇（头内容词覆盖 ≥ 50% 且 ≥ 2 票）：danbooru tag 摘要 → LLM（2026-09-28：tag 选取改 rank-top5，见 _topTags）；L1 单张簇 tag 同源。
/// - L4 VLM 兜底（其余多张簇）：返回清单，由调用方走
///   EventVlmNamer(kind: VlmNamerKind.cluster)（2026-11-08 折叠）
///
/// LLM 模型：qwen3.7-flash（MAAS 端点，enable_thinking=false 关推理）。
/// namingRules 反「以偏概全」注入全部 prompt（AppConfig.namingRules）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import '../../core/db/ocr_meta_dao.dart';
import '../../core/db/photo_tag_dao.dart';

enum NamingRoute { single, ocr, tag, vlm }

class ClusterRoute {
  const ClusterRoute(this.clusterId, this.route, this.photoIds);
  final String clusterId;
  final NamingRoute route;
  final List<String> photoIds;
}

class NamingService {
  NamingService({
    required this.tags,
    required this.ocr,
    required this.clusters,
  });

  /// 进程内共享连接池（同 enrich_client idiom）：每请求 new HttpClient
  /// 在 2026-09-17 真机实证会累积 socket 状态到 OOM。
  static final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  final Map<String, PhotoTagRow> tags; // photoId → tag
  final Map<String, OcrRow> ocr; // photoId → ocr
  final Map<String, List<String>> clusters; // clusterId → photoIds

  /// 判据常数（P0 实测校准值）
  static const double tauDensity = 4.5; // OCR 文字框面积占比 %
  static const double coverMin = 0.50; // 头内容词覆盖率
  static const int votesMin = 2; // 头内容词绝对票数
  static const int ocrCharsForSingle = 20; // 单张簇 OCR 截断
  static const int ocrCharsForText = 600; // 文本簇 OCR 截断

  /// 元标签集合（P0 META_TAGS 移植）
  static const _metaTags = {
    'no_humans', 'realistic', 'photorealistic', 'animal_focus', 'looking_at_viewer',
    'simple_background', 'white_background', 'highres', 'absurdres', 'masterpiece',
    'lowres', 'normal_quality', 'worst_quality', 'best_quality', 'old', 'early', 'recent',
    'indoors', 'outdoors', 'day', 'night', 'monochrome', 'greyscale',
  };

  /// 分流：遍历全部簇，按判据分配到四级
  List<ClusterRoute> routeClusters() {
    final routes = <ClusterRoute>[];
    for (final entry in clusters.entries) {
      final cid = entry.key;
      final pids = entry.value;
      final n = pids.length;
      if (n == 1) {
        routes.add(ClusterRoute(cid, NamingRoute.single, pids));
        continue;
      }
      // L2: OCR 密度中位 ≥ τ（2026-09-17 单位修正：OcrRow.density 是
      // 0-1 分数，tauDensity 是 P0 百分数口径——旧版直接比导致 L2 自
      // S4 起从未触发，真机 naming L1-L3=0 的根因之一）。
      final dens = [for (final p in pids) ocr[p]?.density ?? 0.0];
      dens.sort();
      final med = dens.isEmpty ? 0.0 : dens[dens.length ~/ 2];
      if (med * 100 >= tauDensity) {
        routes.add(ClusterRoute(cid, NamingRoute.ocr, pids));
        continue;
      }
      // L3: 头内容词覆盖 ≥ 50% 且 ≥ 2 票（2026-09-17 WeMM 尺度重校：
      // danbooru 分数带 0.9+，WeMM tag 分数带 0.036-0.586——score 门
      // 0.5 几乎全灭、sum/n 覆盖率恒不达 0.5。改**计票制**：
      // photo 的 rawTags 经 _topTags（rank-top5）选取后该 tag 记 1 票，
      // votes/n≥50%。）
      final votes = _contentTagVotes(pids);
      if (votes.isNotEmpty) {
        final top = votes.entries.first;
        if (top.value / n >= coverMin && top.value >= votesMin) {
          routes.add(ClusterRoute(cid, NamingRoute.tag, pids));
          continue;
        }
      }
      // L4: VLM 兜底
      routes.add(ClusterRoute(cid, NamingRoute.vlm, pids));
    }
    return routes;
  }

  /// tag 选取（2026-09-28 重校）：**rank-top5**——按分数取前 5 个非元
  /// 标签，不设绝对分门。背景：标签模型两度更替（WeMM 0.9+ 带 →
  /// enrich_fc 0.10-0.30 带，实测 p50 0.173），绝对门 0.40 恒不触达、
  /// 单张 listing tags 全空。rank 方案对分数量纲免疫；票数门仍由
  /// routeClusters 的 覆盖≥50% 且 ≥2 票 把关，噪声须跨半数成员复现才算数。
  static const int tagTopK = 5;

  static List<(String, double)> _topTags(List<dynamic> rawTags) {
    final vals = <(String, double)>[];
    for (final t in rawTags) {
      if (t.length >= 2 && t[0] is String && t[1] is num) {
        final name = t[0] as String;
        if (!_metaTags.contains(name)) {
          vals.add((name, (t[1] as num).toDouble()));
        }
      }
    }
    vals.sort((a, b) => b.$2.compareTo(a.$2));
    final seen = <String>{};
    final out = <(String, double)>[];
    for (final v in vals) {
      if (seen.add(v.$1)) out.add(v);
      if (out.length >= tagTopK) break;
    }
    return out;
  }

  /// 头内容词计票（rank-top5 版，P0 top_content_tags 语义）：
  /// photo 的 rawTags 经 _topTags 选取的 tag 各记 1 票（每 photo
  /// 每 tag 至多 1 票），取前 8 photo 统计。
  Map<String, int> _contentTagVotes(List<String> pids) {
    final cnt = <String, int>{};
    for (final p in pids.take(8)) {
      final tag = tags[p];
      if (tag == null) continue;
      for (final (name, _) in _topTags(tag.rawTags)) {
        cnt[name] = (cnt[name] ?? 0) + 1;
      }
    }
    final sorted = cnt.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return {for (final e in sorted) e.key: e.value};
  }

  /// 构建 LLM 输入 listing（P0 build_listing 移植）
  @visibleForTesting
  String buildListing(List<ClusterRoute> items, NamingRoute kind) {
    final lines = <String>[];
    for (final r in items) {
      final cid = r.clusterId;
      final pids = r.photoIds;
      String body;
      if (kind == NamingRoute.ocr) {
        final text = _ocrText(pids, ocrCharsForText);
        body = 'ocr[${text.isEmpty ? '(无文字)' : text}]';
      } else if (kind == NamingRoute.single) {
        final tag = tags[pids.first];
        final tagList = tag == null
            ? '无'
            : _topTags(tag.rawTags).map((t) => t.$1).join(', ');
        final oRaw = ocr[pids.first]?.text.replaceAll('\n', ' ') ?? '';
        final o = oRaw.substring(0, oRaw.length.clamp(0, ocrCharsForSingle));
        body = 'tags[$tagList]${o.trim().isNotEmpty ? ' ocr[$o]' : ''}';
      } else {
        final cnt = _contentTagVotes(pids);
        final sorted = cnt.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
        final tagStr = sorted.take(6).map((e) => '${e.key}:${e.value}票').join(', ');
        body = 'tags[$tagStr]';
      }
      lines.add('$cid: $body');
    }
    return lines.join('\n');
  }

  /// OCR 文本拼接（P0 ocr_text 移植）
  String _ocrText(List<String> pids, int limit) {
    final buf = <String>[];
    var total = 0;
    for (final p in pids) {
      final t = ocr[p]?.text.replaceAll('\n', ' ').trim() ?? '';
      if (t.isEmpty) continue;
      buf.add(t.substring(0, (limit - total).clamp(0, t.length)));
      total += t.length;
      if (total >= limit) break;
    }
    return buf.join(' ').trim();
  }

  /// 调用 LLM 命名（P0 call_llm 移植）
  Future<Map<String, String>> callLlm(NamingRoute kind, List<ClusterRoute> items) async {
    final listing = buildListing(items, kind);
    final nLines = listing.split('\n').length;
    final head = '输入共 $nLines 行, 输出必须恰好 $nLines 条 JSON, 每行一条不可遗漏。';
    final prompt = _prompts[kind]!.replaceAll('%s', listing);
    final payload = {
      'model': 'qwen3.7-flash',
      'enable_thinking': false,
      'temperature': 0.2,
      'max_tokens': 2000,
      'messages': [
        {'role': 'user', 'content': '$head\n${AppConfig.namingRules}\n$prompt'},
      ],
    };
    // 网络镜 F4（2026-11-10）：此前整段零超时——MaaS 接受 TCP 后不响应
    // 时 `req.close()` 永不完成，命名 stage 挂死管线（watchdog 只打日志），
    // 3 次重试是顺序后置的、第一次挂死就永不触发；client 也不在 finally 里
    // close，任何抛出都泄漏 socket。现在：连接/整请求/读体三处有界，client
    // 共享单例（enrich_client 同 idiom——每次 new HttpClient 曾致真机 OOM），
    // 每次尝试独立计时，超时按失败进入下一轮退避。
    for (var a = 0; a < 3; a++) {
      try {
        final req = await _http.postUrl(Uri.parse(AppConfig.plusBaseUrl));
        req.headers.set('Authorization', 'Bearer ${AppConfig.defaultJudgeKey}');
        req.headers.set('Content-Type', 'application/json');
        req.add(utf8.encode(jsonEncode(payload)));
        final resp = await req.close().timeout(const Duration(seconds: 60));
        if (resp.statusCode == 200) {
          final body = await resp
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 60));
          final json = jsonDecode(body) as Map<String, dynamic>;
          final txt = ((json['choices'] as List)[0]['message']['content'] as String? ?? '').trim();
          final match = RegExp(r'\[.*\]', dotAll: true).firstMatch(txt);
          if (match == null) {
            return {};
          }
          final arr = jsonDecode(match.group(0)!) as List;
          return {
            for (final d in arr)
              if (d is Map && d['id'] != null && d['name'] != null)
                d['id'] as String: d['name'] as String,
          };
        }
        await Future.delayed(Duration(seconds: 3 * (a + 1)));
      } catch (e) {
        debugPrint('[naming] LLM attempt $a failed: $e');
        await Future.delayed(Duration(seconds: 3 * (a + 1)));
      }
    }
    return {};
  }

  /// prompt 模板（P0 PROMPTS 移植）
  static const _prompts = {
    NamingRoute.ocr: '你是相册整理器。每行: 簇ID: ocr[该组照片中的文字]。\n%s\n\n给每组起中文目录名: 不超过14字, 具体不泛词, 优先使用文字里的主题词。只输出JSON数组 [{"id":"...","name":"..."}]。',
    NamingRoute.tag: '你是相册整理器。每行: 簇ID: tags[内容标签:票数]。\n%s\n\n给每组起中文目录名: 不超过14字, 具体不泛词, 突出主体。只输出JSON数组 [{"id":"...","name":"..."}]。',
    NamingRoute.single: '你是相册整理器。每行: 簇ID: tags[视觉标签] ocr[图中文字](单张照片)。\n%s\n\n给每组起中文目录名: 不超过12字, 具体不泛词, 图中文字可作线索; 标签太少信息不足时 name 输出 "规则名"。只输出JSON数组 [{"id":"...","name":"..."}]。',
  };

  /// 批量命名（P0 main 移植）：L1-L3 走 LLM，L4 返回清单
  Future<({Map<String, String> names, List<String> vlmTodo})> nameAll({int batch = 5}) async {
    final routes = routeClusters();
    final names = <String, String>{};
    final vlmTodo = <String>[];
    final jobs = <(NamingRoute, List<ClusterRoute>)>[];
    for (final kind in [NamingRoute.ocr, NamingRoute.tag, NamingRoute.single]) {
      final items = routes.where((r) => r.route == kind).toList();
      for (var i = 0; i < items.length; i += batch) {
        jobs.add((kind, items.sublist(i, (i + batch).clamp(0, items.length))));
      }
    }
    // 全并发：所有批同时发（qwen3.7-flash TPM 5M 配额下 27 请求全并发无压力）
    final futures = <Future<void>>[];
    for (final (kind, items) in jobs) {
      futures.add(() async {
        final got = await callLlm(kind, items);
        for (final r in items) {
          if (got.containsKey(r.clusterId) && got[r.clusterId] != '规则名') {
            names[r.clusterId] = got[r.clusterId]!;
          }
        }
      }());
    }
    await Future.wait(futures);
    // L4: VLM 兜底清单
    for (final r in routes) {
      if (r.route == NamingRoute.vlm) {
        vlmTodo.add(r.clusterId);
      }
    }
    return (names: names, vlmTodo: vlmTodo);
  }
}

/// 命名输入门（2026-09-29 默认化）：只保留未名簇——已命名簇（L1-L3/VLM/
/// 用户精修）不再进入命名输入，重复管线调用零 LLM 成本，且名字不再被
/// 后续 L3 tag 名覆盖。`namedIds` = 库内 name 非空的 clusterId 集合。
Map<String, List<String>> unnamedOnly(
  Map<String, List<String>> clusters,
  Set<String> namedIds,
) =>
    {
      for (final e in clusters.entries)
        if (!namedIds.contains(e.key)) e.key: e.value,
    };
