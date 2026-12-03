/// M5 重复与相似清理（P0 dedup_scan.py 移植，2026-09-02 台账跟改，
/// 用户拍板进 MVP）。
///
/// 三层（阈值经 P0 黄金组标定：**pHash≤6 ∪ dHash≤4 并查集**，
/// 单独 pHash≤6 对连拍变体召回不足（golden 34 张漏 9），补 dHash
/// 后 golden 召回 34/34，额外组抽查均为 `_01` 改名副本/同秒连拍
/// 等 P0 dHash 漏掉的真重复）：
/// 1. pHash(S1 落库) 海明 ≤6 **或** dHash(缩略图现算) 海明 ≤4
///    → 近重复组，并查集聚组；
/// 2. 视觉向量 cos ≥[cosThreshold] → 相似组（连拍/同场景，非重复），
///    排除已在重复组内的；
/// 3. 组内择优：拉普拉斯方差（清晰度代理，越大越锐）→ keep 建议。
/// 纯本地 0 API。只报告不删除（UI 用户确认后软删）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/db/app_database.dart';
import '../../core/utils/img_hash.dart';
import 'pairing.dart';

/// compute 隔离区入参（全部可发送：基本类型 + List/Map）。
class DedupInput {
  const DedupInput({
    required this.ids,
    required this.phashes,
    required this.vecIds,
    required this.vecs,
    required this.thumbPaths,
    this.dhashes = const {},
    this.hamThreshold = 6,
    // WeMM 重校（2026-09-17，calib_dedup.py 组规模对豆包基线）：0.92→0.94。
    this.cosThreshold = 0.94,
  })  : assert(hamThreshold >= 0 && hamThreshold <= 64,
            'hamThreshold 须在 [0,64]（64-bit 哈希最大距离）'),
        assert(cosThreshold > 0.5 && cosThreshold <= 1.0,
            'cosThreshold 须在 (0.5,1.0]（WeMM 标定 0.94）');

  final List<String> ids;
  final List<int?> phashes;
  final List<String> vecIds;
  final List<Float32List> vecs;
  final Map<String, String> thumbPaths;

  /// 入库 dHash（photo_meta.dhash）；有值的行不再解码缩略图。
  final Map<String, int> dhashes;
  final int hamThreshold;
  final double cosThreshold;
}

class DupGroup {
  const DupGroup({required this.members, required this.keep, required this.lapVars});

  final List<String> members;
  final String keep;
  final Map<String, double> lapVars;
}

class SimGroup {
  const SimGroup({required this.members, required this.meanCos});

  final List<String> members;
  final double meanCos;
}

class DedupReport {
  const DedupReport(
      {this.dupGroups = const [], this.simGroups = const [], this.stale = false});

  final List<DupGroup> dupGroups;
  final List<SimGroup> simGroups;

  /// B1-6：主 key 未变但 dedup_merge 指纹变化——复用旧报告，内容可能已过期。
  final bool stale;
}

/// 并查集聚组（P0 同款；纯函数，单测锚点）：成对边 → 连通分量。
/// 返回 ≥2 成员的组，成员按字典序。
List<List<String>> groupByPairs(Iterable<(String, String)> pairs) {
  final uf = _Uf();
  for (final (a, b) in pairs) {
    uf.union(a, b);
  }
  final groups = <String, List<String>>{};
  for (final p in uf.parent.keys) {
    groups.putIfAbsent(uf.find(p), () => []).add(p);
  }
  return [
    for (final g in groups.values)
      if (g.length > 1) g..sort(),
  ];
}

class _Uf {
  final Map<String, String> parent = {};

  String find(String x) {
    parent.putIfAbsent(x, () => x);
    while (parent[x] != x) {
      parent[x] = parent[parent[x]]!;
      x = parent[x]!;
    }
    return x;
  }

  void union(String a, String b) => parent[find(a)] = find(b);
}

/// dHash 内存缓存（id→64bit）；缩略图不变（S1 生成后只读）。
/// 注意：compute 每次起新 isolate，本缓存只在单次扫描内命中——跨扫描
/// 从不命中（K1 核实）。跨扫描复用靠 [DedupInput.dhashes]（入库 dHash），
/// 解码只补 dhash 为空的行；`_dhashCache` 只服务这部分。
final _dhashCache = <String, int>{};

/// 全量扫描（compute 隔离区执行）。
DedupReport scanDedup(DedupInput input) {
  // 1) 近重复：pHash（S1 落库，O(n²) 海明整数比较）∪ dHash（缩略图
  // 现算 8x9 梯度位，仅对有 pHash 疑似的库全量两两比）。
  final sw = Stopwatch()..start();
  final ph = <String, int>{};
  for (var i = 0; i < input.ids.length; i++) {
    final h = input.phashes[i];
    if (h != null) ph[input.ids[i]] = h;
  }
  // dHash：入库值（photo_meta.dhash）有值即复用，不解码缩略图（P1）；
  // 缺入库值的行现算（缩略图解码失败 = 无该路证据），带内存缓存，
  // 重复进页不再反复解码（image 包纯 Dart 解码很慢）。
  final dh = <String, int>{};
  var decoded = 0; // 只计真正解码的张数
  for (final e in input.thumbPaths.entries) {
    final stored = input.dhashes[e.key];
    if (stored != null) {
      dh[e.key] = stored;
      continue;
    }
    final cached = _dhashCache[e.key];
    if (cached != null) {
      dh[e.key] = cached;
      continue;
    }
    decoded++;
    final h = dhashOfThumb(e.value);
    if (h != null) {
      _dhashCache[e.key] = h;
      dh[e.key] = h;
    }
  }
  // K1：分段计时（设备轮据此外推——解码线性、配对二次）。
  debugPrint('[dedup-scan] 缩略图 ${input.thumbPaths.length} 张，解码 $decoded 张 '
      '${sw.elapsedMilliseconds}ms');
  final plist = ph.keys.toList()..sort();
  final n = plist.length;
  // P2：物化成连续数组再配对（去逐对 String 键 Map 查找）；dHash 缺项标 0
  // 配 hasD 标记，缺 dHash 的对不收入。
  final pArr = Int64List(n);
  final dArr = Int64List(n);
  final hasD = Uint8List(n);
  for (var i = 0; i < n; i++) {
    final id = plist[i];
    pArr[i] = ph[id]!;
    final d = dh[id];
    if (d != null) {
      dArr[i] = d;
      hasD[i] = 1;
    }
  }
  sw.reset();
  final idxPairs = <(int, int)>[
    ...hammingPairs(pArr, input.hamThreshold),
    for (final (i, j) in hammingPairs(dArr, 4))
      if (hasD[i] == 1 && hasD[j] == 1) (i, j),
  ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  // 去重（同一对同时满足 pHash 与 dHash）并映射回 id：顺序与旧双循环一致。
  final dupPairs = <(String, String)>[
    for (var k = 0; k < idxPairs.length; k++)
      if (k == 0 || idxPairs[k] != idxPairs[k - 1])
        (plist[idxPairs[k].$1], plist[idxPairs[k].$2]),
  ];

  // 清晰度不在这里算：纯 Dart 解码约 50ms/张，是首扫最慢的一段（测试库 306 张
  // 约 15 秒，比同机向量配对慢一个量级）。隔离区只留占位，主 isolate 收到
  // 回复后用引擎原生解码补（_fillSharpness）；keep 先记首个成员。
  final dupGroups = <DupGroup>[];
  final dupAll = <String>{};
  for (final g in groupByPairs(dupPairs)) {
    dupAll.addAll(g);
    dupGroups.add(DupGroup(members: g, keep: g.first, lapVars: const {}));
  }
  dupGroups.sort((a, b) => b.members.length.compareTo(a.members.length));
  // K1 分段计时：配对行只量配对，清晰度行在主 isolate 打。
  debugPrint('[dedup-scan] 配对 pHash $n 张 ${sw.elapsedMilliseconds}ms');

  // 2) 向量相似组（排除已在重复组的）。
  final vecIds = [
    for (final p in input.vecIds)
      if (!dupAll.contains(p)) p,
  ];
  final vecOf = <String, Float32List>{};
  for (var i = 0; i < input.vecIds.length; i++) {
    vecOf[input.vecIds[i]] = _normalize(input.vecs[i]);
  }
  final m = vecIds.length;
  sw.reset();
  // P2：物化 + 四车道点积（共享助手），输出 (i, j) 升序与旧双循环同序。
  final simPairs = [
    for (final (i, j, s) in cosPairs(
        [for (final id in vecIds) vecOf[id]!], input.cosThreshold))
      (vecIds[i], vecIds[j], s),
  ];
  debugPrint('[dedup-scan] 向量 $m 张 ${sw.elapsedMilliseconds}ms');
  final simGroups = <SimGroup>[
    for (final g in groupByPairs([for (final p in simPairs) (p.$1, p.$2)]))
      SimGroup(members: g, meanCos: _meanOf(g, simPairs)),
  ]..sort((a, b) => b.members.length.compareTo(a.members.length));
  return DedupReport(dupGroups: dupGroups, simGroups: simGroups);
}

double _meanOf(List<String> g, List<(String, String, double)> pairs) {
  final set = g.toSet();
  var sum = 0.0;
  var cnt = 0;
  for (final (a, b, s) in pairs) {
    if (set.contains(a) && set.contains(b)) {
      sum += s;
      cnt++;
    }
  }
  return cnt > 0 ? sum / cnt : 0.0;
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

/// K1：同一份库内容只扫一次（进程内、纯拉取式）。
///
/// 键 = 库文件 + 库内容指纹（活行数 + 最大 id + pHash/dHash 分量和 + 
/// visual_vec 行数，一条 COUNT/MAX/SUM，P3）。指纹相同 → 返回上次报告；
/// 已有扫描在跑 → 并入；否则起新扫描。失败时清掉在途 future，下一次调用
/// 重扫。库变化不在后台重算——下一次调用付一次（每张新入库的照片、每次
/// 重算哈希都改变指纹）。
///
/// 解码只补 dhash 为空的行（入库 dHash 经 [DedupInput.dhashes] 复用；
/// 视频行只有 phash）；compute 每次起新 isolate，[`_dhashCache`] 跨扫描
/// 从不命中，它只服务这部分补解码。
String? _lastScanKey;
String? _lastMergeFingerprint;
DedupReport? _lastReport;
Future<DedupReport>? _inFlight;
Isolate? _activeIsolate;
ReceivePort? _activePort;
Completer<DedupReport>? _activeCompleter;

/// isolate 回复：成功带报告，失败只带异常类型名与栈文本（不回传原文）。
class _DedupReply {
  const _DedupReply({this.report, this.error, this.stack});
  final DedupReport? report;
  final Object? error;
  final String? stack;
}

void _dedupIsolateEntry((SendPort, DedupInput) args) {
  final (send, input) = args;
  try {
    send.send(_DedupReply(report: scanDedup(input)));
  } catch (e, st) {
    send.send(_DedupReply(error: e, stack: st.toString()));
  }
}

/// 停止在飞的查重扫描（A2-3）：kill isolate + 关闭端口 + 以 StateError 结束 future。
/// 无在飞扫描时立刻 no-op；inFlight 由 _scanOnce 的 finally 清，不在此手工碰。
void cancelDedupScan() {
  final iso = _activeIsolate;
  final completer = _activeCompleter;
  if (iso == null && completer == null) return;
  _activeIsolate = null;
  _activeCompleter = null;
  _activePort?.close();
  _activePort = null;
  iso?.kill(priority: Isolate.immediate);
  if (completer != null && !completer.isCompleted) {
    completer.completeError(StateError('查重已停止'));
  }
}

/// 键 = 库文件 | 活照片数 | 最大活 id | pHash 分量和 | dHash 分量和 | 向量行数。
/// 哈希分量（P3）让「同 id 重算哈希（reenrich）」也触发重扫；取模只为压成
/// 小整数。单条 SQL，原 photoMeta.count() 一查并入 c。
String _scanKey(AppDatabase db) {
  final r = db.db
      .select('SELECT COUNT(*) AS c, MAX(id) AS m, '
          'COALESCE(SUM(phash % 1000007), 0) AS p, '
          'COALESCE(SUM(dhash % 1000007), 0) AS d '
          'FROM photo_meta WHERE deleted = 0')
      .first;
  return '${db.file.path}|${r['c']}|${r['m']}|${r['p']}|${r['d']}'
      '|${db.visualVec.count()}';
}

/// B1-6：去重成员表的独立指纹（只读，零内容字段）。行数与最大写入时间
/// 拼接；空表='0|0'。主 key（行数/最大 id/向量数）不变但成员关系重算时
/// 靠它判报告过期；replaceAll 全清后按 now 重写 created_at，重算必变。
String dedupMergeFingerprint(AppDatabase db) {
  final row = db.db
      .select('SELECT COUNT(*) AS n, MAX(created_at) AS t FROM dedup_merge')
      .first;
  final t = row['t'];
  return '${row['n'] as int}|${t ?? 0}';
}

/// 进程外缓存的算法版本：阈值 6／4／0.94、聚组或择优规则任一变化时 bump。
const int kDedupScanAlgoVersion = 1;

/// 只重置进程内三级缓存；不动在飞 future（新测试用）。
@visibleForTesting
void resetDedupScanCacheForTest() {
  _lastScanKey = null;
  _lastMergeFingerprint = null;
  _lastReport = null;
}

String _dedupCachePath(AppDatabase db) => '${db.file.path}.dedup.json';

/// 读旁车：不存在／解析失败／字段缺失 → null（fail-open，只认合法结构）。
Map<String, Object?>? _readDedupCache(AppDatabase db) {
  try {
    final text = File(_dedupCachePath(db)).readAsStringSync();
    final raw = jsonDecode(text);
    if (raw is! Map<String, dynamic>) return null;
    if (raw['v'] is! int ||
        raw['key'] is! String ||
        raw['vec'] is! String ||
        raw['merge'] is! String ||
        raw['dup'] is! List ||
        raw['sim'] is! List) {
      return null;
    }
    for (final g in raw['dup'] as List) {
      if (g is! Map ||
          g['keep'] is! String ||
          g['m'] is! List ||
          g['lap'] is! Map) {
        return null;
      }
      for (final m in g['m'] as List) {
        if (m is! String) return null;
      }
      for (final e in (g['lap'] as Map).entries) {
        if (e.key is! String || e.value is! num) return null;
      }
    }
    for (final g in raw['sim'] as List) {
      if (g is! Map || g['m'] is! List || g['c'] is! num) return null;
      for (final m in g['m'] as List) {
        if (m is! String) return null;
      }
    }
    return raw;
  } catch (_) {
    return null;
  }
}

DedupReport _decodeDedupReport(Map<String, Object?> raw) =>
    DedupReport(
      dupGroups: [
        for (final g in raw['dup']! as List)
          DupGroup(
            members: List<String>.from(g['m'] as List),
            keep: g['keep'] as String,
            lapVars: {
              for (final e in (g['lap'] as Map).entries)
                e.key as String: (e.value as num).toDouble(),
            },
          ),
      ],
      simGroups: [
        for (final g in raw['sim']! as List)
          SimGroup(
            members: List<String>.from(g['m'] as List),
            meanCos: (g['c'] as num).toDouble(),
          ),
      ],
    );

/// 写旁车：先 .tmp 再 rename；异常只 debugPrint 类型名（失败不遮扫描成功）。
void _writeDedupCache(AppDatabase db, String key, DedupReport report) {
  try {
    final path = _dedupCachePath(db);
    final tmp = File('$path.tmp');
    final payload = {
      'v': kDedupScanAlgoVersion,
      'key': key,
      'vec': vecWordsFingerprint(db.visualVec.loadAll()),
      'merge': dedupMergeFingerprint(db),
      'dup': [
        for (final g in report.dupGroups)
          {
            'keep': g.keep,
            'm': g.members,
            'lap': g.lapVars,
          },
      ],
      'sim': [
        for (final g in report.simGroups)
          {
            'm': g.members,
            'c': g.meanCos,
          },
      ],
    };
    tmp.writeAsStringSync(jsonEncode(payload));
    tmp.renameSync(path);
  } catch (e) {
    debugPrint('[dedup-scan] 进程外缓存写入失败：${e.runtimeType}');
  }
}

/// 文件命中尝试：四项（版本/键/向量内容/成员表）全等才返回报告。
/// [vec] 由调用方只在文件存在且键相符时算一次（每进程至多一次）。
DedupReport? _dedupCacheHit(Map<String, Object?> raw, String key, String? vec,
    String merge, List<String> reasons) {
  if (raw['v'] != kDedupScanAlgoVersion) {
    reasons.add('版本');
    return null;
  }
  if (raw['key'] != key) {
    reasons.add('键变');
    return null;
  }
  if (raw['vec'] != vec) {
    reasons.add('向量变');
    return null;
  }
  if (raw['merge'] != merge) {
    reasons.add('成员表变');
    return null;
  }
  return _decodeDedupReport(raw);
}

/// [scan]：实际扫描函数，默认 [_scan]；测试注入用于制造失败/计数。
Future<DedupReport> dedupScan(AppDatabase db,
    {Future<DedupReport> Function(AppDatabase db)? scan,
    Duration debugDelay = Duration.zero,
    bool force = false}) {
  final key = _scanKey(db);
  final last = _lastReport;
  if (!force && key == _lastScanKey && last != null) {
    if (dedupMergeFingerprint(db) != _lastMergeFingerprint) {
      // 主 key 未变、成员关系变了：复用旧报告但标 stale（不改缓存对象）。
      // 进程内路径的 stale 语义本任务不动；进程外走四项全等重扫。
      return Future.value(DedupReport(
          dupGroups: last.dupGroups, simGroups: last.simGroups, stale: true));
    }
    return Future.value(last);
  }
  if (!force && scan == null && (key != _lastScanKey || last == null)) {
    final file = File(_dedupCachePath(db));
    if (file.existsSync()) {
      final raw = _readDedupCache(db);
      final reasons = <String>[];
      final vec = raw != null && raw['key'] == key
          ? vecWordsFingerprint(db.visualVec.loadAll())
          : null;
      final cached = raw == null
          ? null
          : _dedupCacheHit(
              raw, key, vec, dedupMergeFingerprint(db), reasons);
      if (cached != null) {
        _lastScanKey = key;
        _lastMergeFingerprint = dedupMergeFingerprint(db);
        _lastReport = cached;
        debugPrint('[dedup-scan] 进程外缓存命中');
        return Future.value(cached);
      }
      debugPrint('[dedup-scan] 进程外缓存未命中（原因：'
          '${reasons.isEmpty ? '损坏' : reasons.join('｜')}）');
    } else {
      debugPrint('[dedup-scan] 进程外缓存未命中（原因：缺失）');
    }
  }
  final running = _inFlight;
  if (running != null) return running;
  final future = _scanOnce(
      db, key, scan ?? ((db) => _scan(db, debugDelay: debugDelay)),
      persist: scan == null);
  _inFlight = future;
  return future;
}

Future<DedupReport> _scanOnce(AppDatabase db, String key,
    Future<DedupReport> Function(AppDatabase db) scan,
    {required bool persist}) async {
  try {
    final report = await scan(db);
    _lastScanKey = key;
    _lastMergeFingerprint = dedupMergeFingerprint(db);
    _lastReport = report;
    if (persist) _writeDedupCache(db, key, report);
    return report;
  } on StateError {
    rethrow; // 取消/失败已带安全文案（只含类型名），不二次包装
  } catch (e) {
    // 与 isolate 回复的 _DedupReply.error 同口径：只抛类型名，不带原文。
    throw StateError('查重失败：${e.runtimeType}');
  } finally {
    _inFlight = null; // 失败也走到这里：下一次调用重扫，不并入已死的 future
  }
}

/// 主 isolate 包装：从 db 装输入 → 起可取消 isolate 扫描。
/// debugDelay 只在主 isolate 的 spawn 前制造测试窗口，不进 DedupInput。
Future<DedupReport> _scan(AppDatabase db,
    {Duration debugDelay = Duration.zero}) async {
  final metas = db.photoMeta.listAll(); // deleted = 0
  final live = {for (final m in metas) m.id};
  // loadAll() 不滤软删（软删后向量行留着）：不收窄会让已删照片进相似组。
  final corpus = {
    for (final e in db.visualVec.loadAll().entries)
      if (live.contains(e.key)) e.key: e.value,
  };
  final input = DedupInput(
    ids: [for (final m in metas) m.id],
    phashes: [for (final m in metas) m.phash],
    vecIds: corpus.keys.toList(),
    vecs: [for (final v in corpus.values) v],
    thumbPaths: {
      for (final m in metas)
        if (m.thumbPath != null) m.id: m.thumbPath!,
    },
    dhashes: {for (final m in metas) if (m.dhash != null) m.id: m.dhash!},
    hamThreshold: 6,
    cosThreshold: 0.94,
  );
  // O(n²) 比较 + 缩略图 dHash 解码扔进 isolate，主线程只留 loading 动画
  // （此前主 isolate 直跑 = 进页卡死）。拉普拉斯清晰度不进隔离区：回复后
  // 在主 isolate 用引擎原生解码补（_fillSharpness，异步不卡 UI）。
  final port = ReceivePort();
  final completer = Completer<DedupReport>();
  // 延迟窗口内也算在飞：cancelDedupScan 必须先能结束这个 completer。
  // 先挂一个吞错监听：completer 在 _scan 抵达 await 前可能被取消，
  // 无监听的 error 会被框架当未处理异常报红（实际 awaiter 仍收同一错误）。
  completer.future.then((_) {}, onError: (_) {});
  _activeCompleter = completer;
  if (debugDelay > Duration.zero) {
    await Future<void>.delayed(debugDelay);
  }
  if (completer.isCompleted) {
    port.close();
    return completer.future; // 延迟窗内被取消：错误已挂在 completer 上
  }
  final iso = await Isolate.spawn(
      _dedupIsolateEntry, (port.sendPort, input));
  _activeIsolate = iso;
  _activePort = port;
  _activeCompleter = completer;
  port.listen((msg) async {
    final r = msg as _DedupReply;
    port.close();
    _activeIsolate = null;
    _activePort = null;
    if (r.error != null) {
      _activeCompleter = null;
      if (!completer.isCompleted) {
        completer.completeError(StateError('查重失败：${r.error.runtimeType}'));
      }
      return;
    }
    // 清晰度在主 isolate 补（引擎原生解码）。补算期间仍算在飞：这期间
    // cancelDedupScan 照旧以「查重已停止」结束 future，补完不二次完成。
    final filled = await _fillSharpness(r.report!, input.thumbPaths);
    // 只清自己的：补算期间若被取消并起了新扫描，_activeCompleter 已是新扫描的。
    if (identical(_activeCompleter, completer)) _activeCompleter = null;
    if (!completer.isCompleted) completer.complete(filled);
  });
  return completer.future;
}

/// 仅测试接缝：非空时替代「读缩略图字节 + 引擎解码」的清晰度计算（生产恒
/// null，零行为变化）。
@visibleForTesting
Future<double> Function(String path)? sharpnessProbe;

/// 主 isolate 补清晰度：对每个重复组成员算拉普拉斯方差回填 lapVars，keep =
/// 最大者（并列取前，与隔离区旧 reduce `a.value >= b.value ? a : b` 同序）。
/// 缩略图路径缺失／文件缺失／解码失败 → 0（无证据不参与择优，旧口径不变）。
Future<DedupReport> _fillSharpness(
    DedupReport report, Map<String, String> thumbPaths) async {
  final sw = Stopwatch()..start();
  var k = 0;
  final groups = <DupGroup>[];
  for (final g in report.dupGroups) {
    final lvs = <String, double>{};
    for (final pid in g.members) {
      k++;
      lvs[pid] = await _sharpnessOf(thumbPaths[pid]);
    }
    groups.add(DupGroup(
      members: g.members,
      keep: lvs.entries.reduce((a, b) => a.value >= b.value ? a : b).key,
      lapVars: lvs,
    ));
  }
  debugPrint('[dedup-scan] 清晰度 $k 张 ${sw.elapsedMilliseconds}ms');
  return DedupReport(
      dupGroups: groups, simGroups: report.simGroups, stale: report.stale);
}

Future<double> _sharpnessOf(String? path) async {
  if (path == null) return 0;
  try {
    final probe = sharpnessProbe;
    if (probe != null) return await probe(path);
    return await lapVarOfBytes(await File(path).readAsBytes());
  } catch (_) {
    return 0;
  }
}
