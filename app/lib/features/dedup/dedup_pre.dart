/// B9 事前合并层（P0 dedup_pre.py v3 移植，2026-09-03 P0 版）。
///
/// 在 embedding 前与 embedding→OCR 之间插两层"相似图合并为代表"：
/// - **stage1**（省 embedding，0 API 成本）：dHash 海明 ≤[AppConfig.dedupDhashMax]
///   且 pHash ≤[AppConfig.dedupPhashMax] 双哈希像素级粗筛 → 同帧连拍
///   只 embed 代表，成员向量拷代表
///   （P0 rebuild_doubao.py 消费 dedup_stage1.json 同构）；
/// - **stage2**（省 OCR/文本向量）：embedding cos ≥[AppConfig.dedupCosMin]
///   语义级 → dHash 漏掉的构图平移/同场景重复，成员不调 OCR，
///   结果继承代表（P0 ocr_full.py 消费 dedup_stage2.json 同构）；
///   stage2 的 skip 天然包含 stage1（成员向量=代表，cos=1），
///   落库时再显式并入 s1 映射（P0 merged_skip = s1 ∪ s2 口径）。
///
/// 端侧持久化：dedup_merge 表（P0 用 json 文件，端侧用 DB 断点语义）。
/// 附带收益：同组进聚类天然同簇（质心吸附），方便分簇。
///
/// 纯本地 0 API。不删除任何照片（软删口径在 M5 dedup_service，阈值不同：
/// M5 dHash≤4 是"删除级"重复，本层 ≤8 是"省调用级"更宽合并）。
///
/// 2026-09-26 收紧（污染事故复盘）：原 stage1 单 dHash ≤8 被扫描件证伪
/// （版面 dHash 高度一致，29 张不同内容互判重复 → 拷贝污染级联），
/// 收紧为 dHash≤4 且 pHash≤6 双验（M5 同库零误判口径）；stage2 cos
/// 0.96→0.97（扫描件真 cos 峰值 0.965 须排除）。历史库清理由
/// schema v19 迁移承担。
///
/// 2026-09-28（B7）：scan 整体退出 stage2（cos 对同构版面无效）——
/// 扫描件只信 stage1 双哈希；调参记录与实证见 pending-backlog B7。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../core/db/dedup_merge_dao.dart';
import '../../core/utils/img_hash.dart';
import '../../core/utils/math_ext.dart';
import '../../domain/photo_meta.dart' show MediaSource;
import '../classify/fc_cluster_client.dart'
    show
        FcClusterHttpResponse,
        FcClusterTransport,
        FcNearDupRequest,
        fcRouteUrl,
        FcClusterIoTransport,
        buildNearDupBody,
        parseNearDupResponse;
import '../dedup/dedup_service.dart' show groupByPairs;
import '../dedup/pairing.dart' show cosPairs, vecWordsFingerprint;
import '../local_mode/active_mode.dart' show ActiveMode, ActiveModePrefs;

/// 合并组（keep=代表，members 含 keep）。
class PreMergeGroup {
  const PreMergeGroup({required this.keep, required this.members});

  final String keep;
  final List<String> members;
}

/// 单轮扫描产物：组列表 + member→keep skip 映射。
class PreMergeResult {
  const PreMergeResult({required this.groups, required this.skip});

  final List<PreMergeGroup> groups;

  /// member（非代表）→ keep。P0 json 的 skip 字段同构。
  final Map<String, String> skip;
}

/// compute 隔离区入参（全部可发送：基本类型 + 集合）。
class PreDedupInput {
  const PreDedupInput({
    required this.ids,
    required this.dhashes,
    required this.phashes,
    required this.thumbPaths,
    this.dhashMax = AppConfig.dedupDhashMax,
    this.phashMax = AppConfig.dedupPhashMax,
  });

  final List<String> ids;
  final List<int?> dhashes;
  final List<int?> phashes;
  final Map<String, String> thumbPaths;
  final int dhashMax;
  final int phashMax;
}

/// 仅测试接缝：非空时替代 lapVarOfThumb 的解码调用（生产恒 null，
/// 零行为变化）。用于锁「同组同路径只解码一次」的 memo 不变式。
double? Function(String?)? lapVarProbe;

/// compute 隔离区入参（stage2）。
class PreDedupVecInput {
  const PreDedupVecInput({
    required this.vecIds,
    required this.vecs,
    this.cosMin = AppConfig.dedupCosMin,
  });

  final List<String> vecIds;
  final List<Float32List> vecs;
  final double cosMin;
}

/// stage1 纯函数：dHash ≤max 且 pHash ≤phashMax 双哈希并查集聚组
/// （2026-09-26 收紧：单 dHash 被扫描件版面一致性证伪），代表 = 拉普拉斯
/// 方差最大（最清晰，P0 lap_var 同口径）。dHash/pHash 任一缺失（null）
/// 的图不参与配对（双验无法完成即不并组）。
PreMergeResult stage1Merge(PreDedupInput input) {
  final dh = <String, int>{};
  final ph = <String, int>{};
  for (var i = 0; i < input.ids.length; i++) {
    final id = input.ids[i];
    final d = input.dhashes[i];
    if (d != null) dh[id] = d;
    final p = input.phashes[i];
    if (p != null) ph[id] = p;
  }
  // 双哈希都非 null 才有资格配对。
  final plist = dh.keys.where(ph.containsKey).toList()..sort();
  final pairs = <(String, String)>[];
  // 2026-11-04 T2: pHash 字节车道鸽巢索引，O(n²) → O(n) 均摊。
  final phashPairs = findPHashPairsPigeonhole(
    [for (final id in plist) ph[id]!],
    input.phashMax,
  );
  for (final (i, j) in phashPairs) {
    if (hammingDistance(dh[plist[i]]!, dh[plist[j]]!) <= input.dhashMax) {
      pairs.add((plist[i], plist[j]));
    }
  }
  final groups = <PreMergeGroup>[];
  final skip = <String, String>{};
  var skippedZeroLapGroups = 0;
  var skippedMembers = 0; // P1-12：跳过的成员计数（可观测性）
  // 每轮一次 memo：同组成员（map 字面量里同一 key 后写覆盖前写）原来每个
  // 成员都解码一次 512×512 缩略图；这里按 id 缓存，缺 id 时按 thumbPath。
  // 只活在本轮 stage1Merge 调用栈内（compute isolate 也一样），跨 run 不持久化。
  final lapMemo = <String, double>{};
  double lapOf(String id) {
    final path = input.thumbPaths[id];
    final key = path ?? 'id:$id';
    return lapMemo.putIfAbsent(
      key,
      () => lapVarProbe?.call(path) ?? lapVarOfThumb(path),
    );
  }

  for (final g in groupByPairs(pairs)) {
    // 代表 = 最清晰（lapVar 最大）；缺缩略图 = 0 分（P0 except: 0.0 同口径）。
    final lvs = {for (final p in g) p: lapOf(p)};
    // P1-12：全零分组（缩略图全缺）不可靠，跳过合并。
    if (lvs.values.every((v) => v == 0)) {
      skippedZeroLapGroups++;
      skippedMembers += g.length;
      continue;
    }
    final keep = lvs.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    groups.add(PreMergeGroup(keep: keep, members: g));
    for (final m in g) {
      if (m != keep) skip[m] = keep;
    }
  }
  if (skippedZeroLapGroups > 0) {
    debugPrint('[album-deduppre] stage1 跳过 $skippedZeroLapGroups 组'
        '（共 $skippedMembers 张，缩略图全缺）');
  }
  return PreMergeResult(groups: groups, skip: skip);
}

/// stage2 纯函数：cos ≥min 并查集聚组（全量已入库向量），代表 = 簇
/// 平均向量最近的成员（P0 cos_groups 同口径：质心最近，非最清晰）。
PreMergeResult stage2Merge(PreDedupVecInput input) {
  final n = input.vecIds.length;
  final vecOf = <String, Float32List>{};
  for (var i = 0; i < n; i++) {
    vecOf[input.vecIds[i]] = _normalize(input.vecs[i]);
  }
  final ids = input.vecIds;
  // P2：物化 + 四车道点积（共享助手）；#209 混合维度在 cosPairs 内恒不比。
  final pairs = [
    for (final (i, j, _) in cosPairs(
        [for (var i = 0; i < n; i++) vecOf[ids[i]]!], input.cosMin))
      (ids[i], ids[j]),
  ];
  final groups = <PreMergeGroup>[];
  final skip = <String, String>{};
  for (final g in groupByPairs(pairs)) {
    // 代表 = 簇均值向量最近的成员（P0：V @ c / nc argmax）。
    final dim = vecOf[g.first]!.length;
    final c = Float32List(dim);
    for (final p in g) {
      final v = vecOf[p]!;
      for (var k = 0; k < dim; k++) {
        c[k] += v[k];
      }
    }
    final cn = _normalize(c);
    String keep = g.first;
    var best = -2.0;
    for (final p in g) {
      final s = _cos(vecOf[p]!, cn);
      if (s > best) {
        best = s;
        keep = p;
      }
    }
    groups.add(PreMergeGroup(keep: keep, members: g));
    for (final m in g) {
      if (m != keep) skip[m] = keep;
    }
  }
  return PreMergeResult(groups: groups, skip: skip);
}

/// stage1 编排（pipeline dedup1 阶段 / debug 通道）：库 → compute 聚组
/// → 落 dedup_merge('s1')。返回 (组数, 省次数)。
Future<(int, int)> rebuildMergeStage1(AppDatabase db) async {
  final metas = db.photoMeta.listAll();
  final s1 = await compute(
    stage1Merge,
    PreDedupInput(
      ids: [for (final m in metas) m.id],
      dhashes: [for (final m in metas) m.dhash],
      phashes: [for (final m in metas) m.phash],
      thumbPaths: {
        for (final m in metas)
          if (m.thumbPath != null) m.id: m.thumbPath!,
      },
    ),
  );
  db.dedupMerge.replaceAll([
    for (final e in s1.skip.entries)
      MergeGroup(memberId: e.key, keepId: e.value, stage: 's1'),
  ]);
  debugPrint('[album-deduppre] stage1 dHash<=${AppConfig.dedupDhashMax}'
      '+pHash<=${AppConfig.dedupPhashMax}: '
      '组=${s1.groups.length} 省embed=${s1.skip.length}');
  return (s1.groups.length, s1.skip.length);
}

/// 2026-11-04 T2: pHash 字节车道鸽巢索引。
/// 鸽巢原理：若汉明距离 H ≤ t，则 8 字节车道中至少有一个车道差异比特数 ≤ floor(t/8)。
/// t=6 时 floor(6/8)=0，即至少一个字节完全相同。
/// 该字节本身必在候选键集合中（8 车道各 1 键=原字节），
/// 故有效对必在候选键碰撞中。
///
/// 2026-11-22（T3/F1）：桶无上限时共享单车道的退化桶会退化到 C(k,2)。
/// 超限桶按全部 C(8,2)=28 车道对子键再分（键=车道对序号+两字节值），
/// 每个子键仍只产生碰撞对，最终候选集合去重，**静默截断禁止**。
/// 召回保证（t=AppConfig.dedupPhashMax=6）：H≤6 ⇒ 至多 6 车道不同 ⇒
/// 至少 8−6=2 车道字节完全相同 ⇒ 这 2 车道构成的 C(8,2) 之一必为
/// 双方共同子键 ⇒ 真近重复对必在 28-子键碰撞候选中。t>6 时此二车道
/// 论证失效，须升级 C(8,3)=56 三车道键（H≤7）或 8 全车道键（H≤8），
/// 禁止沿用 28 对并伪称召回。
/// 注意：只穷举 1 个车道对（如仅 (0,1)）会漏掉差异恰在其它车道、
/// 仅 (6,7) 相同等情况——本实现穷举全部 28 对。
const int _kLanes = 8;
const int _kMaxBucketForSingleKey = 64;

/// 子键编码：车道对 (a,b) —两字节值；a,b<8 各占 2 位，字节各 8 位。
/// 车道对序号曾尝试紧凑编码，但算式碰撞（28 对只出 22 个不同键），
/// 会让同一 hash 的多个车道对落进同一桶→重复索引甚至自配对，
/// 故改用无碰撞的固定位宽编码。
int _lanePairKey(int a, int b, int byteA, int byteB) =>
    (a << 19) | (b << 16) | (byteA << 8) | byteB;

/// 测试/复用出口：给定 64-bit 哈希，返回全部 28 个 (子键, 车道对) 项。
/// 车道 lane 的字节取 (h >> (lane*8)) & 0xFF（lane 0=低 8 位）。
List<(int key, (int, int) lanes)> pHashLanePairKeys(int h) {
  final out = <(int, (int, int))>[];
  for (var a = 0; a < _kLanes; a++) {
    for (var b = a + 1; b < _kLanes; b++) {
      final ba = (h >> (a * 8)) & 0xFF;
      final bb = (h >> (b * 8)) & 0xFF;
      out.add((_lanePairKey(a, b, ba, bb), (a, b)));
    }
  }
  return out;
}

List<(int, int)> findPHashPairsPigeonhole(List<int> hashes, int threshold) {
  // t>6 时下面 C(8,2) 的二车道保证不成立——停在这里，禁止静默退化。
  if (threshold > AppConfig.dedupPhashMax) {
    throw ArgumentError.value(
      threshold,
      'threshold',
      'C(8,2) 车道对子键仅保证 H≤${AppConfig.dedupPhashMax} 的召回；'
      '更大阈值须升级三车道/全车道子键',
    );
  }

  // 第一层（原）单车道字节桶。
  final singleKeys = <int, List<int>>{};
  // 第二层（仅超限桶启用）全部 28 车道对子键桶。
  final pairKeys = <int, List<int>>{};
  final subdivided = <int>{};

  for (var i = 0; i < hashes.length; i++) {
    final h = hashes[i];
    for (var lane = 0; lane < _kLanes; lane++) {
      final byte = (h >> (lane * 8)) & 0xFF;
      final key0 = (lane << 8) | byte;
      (singleKeys[key0] ??= []).add(i);
    }
  }

  // 超限单车道桶：按全部 28 对再分；不丢任何候选（两桶候选合并去重）。
  final subdividedIndices = <int>{};
  for (final entry in singleKeys.entries) {
    if (entry.value.length > _kMaxBucketForSingleKey) {
      subdivided.add(entry.key);
      subdividedIndices.addAll(entry.value);
    }
  }
  for (final i in subdividedIndices) {
    for (final key in pHashLanePairKeys(hashes[i]).map((e) => e.$1).toSet()) {
      (pairKeys[key] ??= []).add(i);
    }
  }

  final candidatePairs = <(int, int)>{};
  void addCandidates(Map<int, List<int>> index) {
    for (final indices in index.values) {
      if (indices.length < 2) continue;
      for (var i = 0; i < indices.length; i++) {
        for (var j = i + 1; j < indices.length; j++) {
          final a = indices[i], b = indices[j];
          candidatePairs.add(a < b ? (a, b) : (b, a));
        }
      }
    }
  }

  // 非超限桶：单键碰撞候选。超限桶：只取子键碰撞候选（单键候选为其超集，
  // 子键候选覆盖 H≤6 全部真对；这样避免在退化大桶上做 O(k²) 的无效枚举）。
  for (final entry in singleKeys.entries) {
    if (subdivided.contains(entry.key)) continue;
    final indices = entry.value;
    if (indices.length < 2) continue;
    for (var i = 0; i < indices.length; i++) {
      for (var j = i + 1; j < indices.length; j++) {
        final a = indices[i], b = indices[j];
        candidatePairs.add(a < b ? (a, b) : (b, a));
      }
    }
  }
  addCandidates(pairKeys);

  final result = <(int, int)>[];
  for (final (i, j) in candidatePairs) {
    if (hammingDistance(hashes[i], hashes[j]) <= threshold) {
      result.add((i, j));
    }
  }

  return result;
}

/// s1∪s2 并集落库前的链压平（#1302 环根修，2026-11-15 diag-enrich）。
///
/// 两张映射各自无环（stage 内 keep 不再作 member 出现），但并集可互相
/// 指认成环——s1: a→b 而 s2: b→a——replaceAll 的 #159 守卫会整轮拒绝
/// （真机实锤：id 1302 每轮确定性失败 78.8s/轮，fail-cap 连锁冻结增量）。
/// 按连通分量收敛：同分量成员收敛到唯一代表 keep，环在合并层不可表达。
/// 代表选择确定性：s1 边指认的 keep 优先（像素级双哈希判据强于语义
/// cos），无 s1 指认的分量取 s2 keep，同级并列取 id 最小者。
/// 同键冲突仍按既有口径 s2 覆盖 s1（merged 字面量语义不变）；输入为
/// 纯 s2（无 s1 行）或两图无跨源交叉时输出恒等。
Map<String, String> flattenSkipUnion(
    Map<String, String> s1, Map<String, String> s2) {
  final merged = <String, String>{...s1, ...s2};
  if (merged.isEmpty) return merged;

  // 并查集：parent 挂树，find 带路径压缩。
  final parent = <String, String>{};
  String find(String x) {
    var r = parent.putIfAbsent(x, () => x);
    while (parent[r] != r) {
      r = parent[r]!;
    }
    var c = x;
    while (parent[c] != r) {
      final n = parent[c]!;
      parent[c] = r;
      c = n;
    }
    return r;
  }

  for (final e in merged.entries) {
    parent.putIfAbsent(e.key, () => e.key);
    parent.putIfAbsent(e.value, () => e.value);
    final ra = find(e.key);
    final rb = find(e.value);
    if (ra != rb) parent[rb] = ra;
  }

  // 每分量收集被指认的 keep，按边来源分账（s1 边=s1[key]==value——
  // 同键被 s2 覆盖的那条记 s2 账）。同级取 id 最小。
  final s1Keep = <String, String>{};
  final s2Keep = <String, String>{};
  void bank(Map<String, String> m, String root, String keep) {
    final cur = m[root];
    if (cur == null || keep.compareTo(cur) < 0) m[root] = keep;
  }

  for (final e in merged.entries) {
    if (s1[e.key] == e.value) {
      bank(s1Keep, find(e.key), e.value);
    } else {
      bank(s2Keep, find(e.key), e.value);
    }
  }

  String keepOf(String root) {
    final k = s1Keep[root] ?? s2Keep[root];
    return k ?? root;
  }

  // 行面=分量全节点（key∪value）：纯 keep 节点被代表选择降级时（如
  // a→b(s1)、b→c(s2) 里 s2 的 keep=c 被 s1 的 keep=b 压掉）也须落
  // c→b 行，否则 c 脱团成孤组。
  return {
    for (final id in parent.keys)
      if (id != keepOf(find(id))) id: keepOf(find(id)),
  };
}

/// 仅测试接缝：注入 /neardup 传输（生产恒 null，使用
/// [FcClusterIoTransport]）。url 覆盖也只用于测试，生产取 [AppConfig.fcClusterUrl]。
FcClusterTransport? nearDupTransportOverride;
String? nearDupUrlOverride;

/// 云端近重复 pairs → 与本地 stage2Merge 同款代表/skip 装配。
/// 服务器只回 pairs；代表选择、s1/s2 压平留端上既有纯函数。
PreMergeResult _stage2FromPairs(
  List<String> ids,
  List<Float32List> vecs,
  List<(String, String)> pairs,
) {
  final vecOf = <String, Float32List>{};
  for (var i = 0; i < ids.length; i++) {
    vecOf[ids[i]] = _normalize(vecs[i]);
  }
  final groups = <PreMergeGroup>[];
  final skip = <String, String>{};
  for (final g in groupByPairs(pairs)) {
    final dim = vecOf[g.first]!.length;
    final c = Float32List(dim);
    for (final p in g) {
      final v = vecOf[p]!;
      for (var k = 0; k < dim; k++) {
        c[k] += v[k];
      }
    }
    final cn = _normalize(c);
    String keep = g.first;
    var best = -2.0;
    for (final p in g) {
      final sc = _cos(vecOf[p]!, cn);
      if (sc > best) {
        best = sc;
        keep = p;
      }
    }
    groups.add(PreMergeGroup(keep: keep, members: g));
    for (final m in g) {
      if (m != keep) skip[m] = keep;
    }
  }
  return PreMergeResult(groups: groups, skip: skip);
}

/// 云端近重复分组：任何失败（5xx/超时/畸形/重发仍 miss）都抛，
/// 由 [rebuildMergeStage2] 整批回落本地 stage2Merge。
Future<PreMergeResult> _stage2ViaCloud({
  required List<String> ids,
  required List<Float32List> vecs,
  required List<String> shas,
  required String url,
  required FcClusterTransport transport,
}) async {
  final vecOf = {for (var i = 0; i < ids.length; i++) ids[i]: vecs[i]};
  // 空 sha 的 id 预带向量：服务端缓存无法按 sha 命中，首轮即 miss。
  var inline = <String, Float32List>{
    for (var i = 0; i < ids.length; i++)
      if (shas[i].isEmpty) ids[i]: vecs[i],
  };
  FcNearDupRequest request() => FcNearDupRequest(
        ids: ids,
        shas: shas,
        cosMin: AppConfig.dedupCosMin,
        inlineVectors: inline,
      );

  final endpoint = fcRouteUrl(url, 'neardup');
  // F-4: 两轮共享一个死线；重发只拿剩余预算，不再按次重置 300s。
  final deadline = DateTime.now().add(
      const Duration(seconds: AppConfig.fcClusterTimeoutSec));
  Duration remaining() {
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) {
      throw TimeoutException('近重复云端整轮超时');
    }
    return left;
  }

  for (var round = 0; round < 2; round++) {
    final resp = await transport.post(
      url: endpoint,
      token: AppConfig.enrichToken,
      body: buildNearDupBody(request()),
      timeout: remaining(),
    );
    if (resp.statusCode == HttpStatus.ok) {
      final bytes = resp.gzipEncoded ? gzip.decode(resp.body) : resp.body;
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('近重复云端返回不是 JSON 对象');
      }
      return _stage2FromPairs(ids, vecs, parseNearDupResponse(decoded, request()));
    }
    final missing = _nearDupMiss(resp);
    if (round == 0 && missing.isNotEmpty) {
      // 400 miss：仅对这些 id 从端上向量补 inline，重发恰好一次。
      inline = {
        ...inline,
        for (final id in missing)
          if (vecOf.containsKey(id)) id: vecOf[id]!,
      };
      if (missing.every(vecOf.containsKey)) continue;
    }
    throw HttpException('近重复云端 HTTP ${resp.statusCode}');
  }
  throw StateError('unreachable');
}

/// 命中服务端 `{error:'neardup cache miss: N ids', missing:[...]}` → 名单；
/// 其他 400（参数错误/畸形 JSON）返回空名单，直接整批回落。
List<String> _nearDupMiss(FcClusterHttpResponse resp) {
  if (resp.statusCode != HttpStatus.badRequest) return const <String>[];
  try {
    final decoded = jsonDecode(utf8.decode(resp.body));
    if (decoded is! Map<String, Object?>) return const <String>[];
    final error = decoded['error'];
    final raw = decoded['missing'];
    if (error is! String ||
        !(error.contains('neardup cache miss') ||
            error.contains('pull cache miss')) ||
        raw is! List) {
      return const <String>[];
    }
    return [for (final e in raw) if (e is String) e];
  } catch (_) {
    return const <String>[];
  }
}

/// 行集合的顺序无关 FNV-1a 64（输出 16 位十六进制）；只供内容指纹用，不是安全哈希。
int fnv1a64(Iterable<String> lines) {
  const int offset = -5182984613904434083;
  const int prime = 1099511628211;
  var h = offset;
  final sorted = lines.toList()..sort();
  for (final line in sorted) {
    for (final code in line.codeUnits) {
      h ^= code;
      h *= prime;
    }
  }
  return h;
}

/// stage2 内容指纹：库路径、向量规模、表内最大 created_at、scan 来源集合、
/// stage1 映射与**向量字节**全进键。同 id 覆盖向量（重 enrich）时行数与
/// created_at 都不变，只有向量内容能发现——故 [vecWordsFingerprint] 必在键内。
String stage2Fingerprint(
  AppDatabase db, {
  required Set<String> scanIds,
  required Map<String, String> stage1,
  required Map<String, Float32List> corpus,
}) {
  final rows = db.db.select(
      'SELECT COALESCE(MAX(created_at), 0) AS m FROM visual_vec');
  final maxCreatedAt = rows.first['m'];
  return '${db.file.path}|${corpus.length}|$maxCreatedAt|'
      '${fnv1a64(scanIds)}|'
      '${fnv1a64([for (final e in stage1.entries) '${e.key}>${e.value}'])}|'
      '${vecWordsFingerprint(corpus)}';
}

/// sidecar 记录（v1：阈值 6/4/0.97 或聚组规则变化时 bump 版本）。
class _Stage2CacheRecord {
  const _Stage2CacheRecord(this.key, this.groups, this.saved, this.rows);

  final String key;
  final int groups;
  final int saved;
  final List<(String, String)> rows;
}

_Stage2CacheRecord? _readStage2Cache(File sidecar, String fingerprint) {
  try {
    if (!sidecar.existsSync()) return null;
    final decoded = jsonDecode(sidecar.readAsStringSync());
    if (decoded is! Map<String, Object?>) return null;
    if (decoded['v'] != 1 || decoded['k'] != fingerprint) return null;
    final g = decoded['g'];
    final s = decoded['s'];
    final raw = decoded['rows'];
    if (g is! int || s is! int || raw is! List) return null;
    final rows = <(String, String)>[];
    for (final e in raw) {
      if (e is! List || e.length != 2 || e[0] is! String || e[1] is! String) {
        return null;
      }
      rows.add((e[0] as String, e[1] as String));
    }
    return _Stage2CacheRecord(fingerprint, g, s, rows);
  } catch (_) {
    return null;
  }
}

void _writeStage2Cache(File sidecar, _Stage2CacheRecord record) {
  try {
    final tmp = File('${sidecar.path}.tmp');
    tmp.writeAsStringSync(jsonEncode({
      'v': 1,
      'k': record.key,
      'g': record.groups,
      's': record.saved,
      'rows': [for (final r in record.rows) [r.$1, r.$2]],
    }));
    tmp.renameSync(sidecar.path);
  } catch (e) {
    debugPrint('[album-deduppre] stage2 旁车写入失败：${e.runtimeType}');
  }
}

/// 仅测试接缝：计算路径进入次数（命中跳过时不变）。
@visibleForTesting
int debugStage2Computes = 0;

/// stage2 编排（pipeline dedup2 阶段 / debug 通道）：全量视觉向量 →
/// compute 聚组 → 落 dedup_merge('s2')（skip = s2 ∪ s1，P0 merged_skip
/// 口径——连拍成员的 OCR/文本向量同样继承代表）。返回 (组数, 省次数)。
Future<(int, int)> rebuildMergeStage2(AppDatabase db,
    {bool force = false}) async {
  final corpus = db.visualVec.loadAll();
  // 2026-09-28（B7）：scan 不参与 s2——同构招生手册版面把 SEM 级 cos 推过
  // 0.97（0686/0710 同页 cos 0.985 去重正确；0699/0682 不同页 cos 0.972
  // 误并）。扫描件真重复由 stage1（dHash≤4 且 pHash≤6，0722/0723 形态）
  // 兜底；s1 映射仍并入 s2 视图（下方 merged）。
  final metas = db.photoMeta.listAll();
  final scanIds = {
    for (final m in metas)
      if (m.mediaSource == MediaSource.scan) m.id,
  };
  final stage1 = db.dedupMerge.loadSkipMapStage1();
  final fingerprint = stage2Fingerprint(db,
      scanIds: scanIds, stage1: stage1, corpus: corpus);
  final sidecar = File('${db.file.path}.dedup2.json');
  final watch = Stopwatch()..start();
  if (!force) {
    final cached = _readStage2Cache(sidecar, fingerprint);
    if (cached != null) {
      // stage1 清表后本轮只剩 s1 行——跳过计算也必须把并集原样写回，
      // 否则检索/聚类/助手等轮外读者看到残缺 skip。
      db.dedupMerge.replaceAll([
        for (final r in cached.rows)
          MergeGroup(memberId: r.$1, keepId: r.$2, stage: 's2'),
      ]);
      debugPrint('[album-deduppre] stage2 跳过（内容未变）: '
          '组=${cached.groups} 省OCR=${cached.saved}');
      return (cached.groups, cached.saved);
    }
  }
  debugStage2Computes++;
  final corpusIds = [
    for (final id in corpus.keys)
      if (!scanIds.contains(id)) id,
  ];
  final vecs = [for (final id in corpusIds) corpus[id]!];
  final url = nearDupUrlOverride ?? AppConfig.fcClusterUrl;
  final useCloud = nearDupTransportOverride != null ||
      (await ActiveModePrefs.current() != ActiveMode.local &&
          url.isNotEmpty &&
          AppConfig.fcClusterServerPull);
  PreMergeResult s2;
  if (useCloud) {
    final shaOfId = {for (final m in metas) m.id: m.sha256};
    try {
      s2 = await _stage2ViaCloud(
        ids: corpusIds,
        vecs: vecs,
        shas: [for (final id in corpusIds) shaOfId[id] ?? ''],
        url: url,
        transport: nearDupTransportOverride ?? const FcClusterIoTransport(),
      );
    } catch (e) {
      // 不做部分回落：groupByPairs 需要全量 pairs，少一对就少并一组。
      final reason = e.toString().replaceAll(RegExp(r'[\r\n]'), ' ');
      final tail = reason.length > 200 ? reason.substring(0, 200) : reason;
      debugPrint('[dedup-neardup] 云端失败，全批 ${corpusIds.length} 张回本地（原因：$tail）');
      s2 = await compute(
        stage2Merge,
        PreDedupVecInput(vecIds: corpusIds, vecs: vecs),
      );
    }
  } else {
    s2 = await compute(
      stage2Merge,
      PreDedupVecInput(vecIds: corpusIds, vecs: vecs),
    );
  }
  // #1302：s1/s2 并集先压平再落库——s1: a→b 与 s2: b→a 并存会让
  // replaceAll 的 #159 环守卫整轮拒绝（每轮确定性失败）。
  final merged = flattenSkipUnion(stage1, s2.skip);
  db.dedupMerge.replaceAll([
    for (final e in merged.entries)
      MergeGroup(memberId: e.key, keepId: e.value, stage: 's2'),
  ]);
  _writeStage2Cache(
    sidecar,
    _Stage2CacheRecord(
      fingerprint,
      s2.groups.length,
      merged.length,
      [for (final e in merged.entries) (e.key, e.value)],
    ),
  );
  debugPrint('[album-deduppre] stage2 cos>=${AppConfig.dedupCosMin}: '
      '组=${s2.groups.length} 省OCR=${merged.length} 用时=${watch.elapsedMilliseconds}ms');
  return (s2.groups.length, merged.length);
}

Float32List _normalize(Float32List v) {
  var n2 = 0.0;
  for (var i = 0; i < v.length; i++) {
    n2 += v[i] * v[i];
  }
  final s = math.sqrt(n2);
  final o = Float32List(v.length);
  if (s == 0) return o;
  for (var i = 0; i < v.length; i++) {
    o[i] = v[i] / s;
  }
  return o;
}

double _cos(Float32List a, Float32List b) {
  // #209：混合维度（换模遗留 1024/1152 并存）不可比——返 0 绝不并组。
  // 原实现按 a.length 迭代：a 更长时 b 越界抛 RangeError（整轮 rebuild
  // 炸、旧映射残留），a 更短时静默截断出伪 cos 可误过阈值。
  if (a.length != b.length) return 0.0;
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}
