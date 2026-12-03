/// fc_cluster 客户端：全量重聚的云端分区通道（只回成员划分）。
///
/// 云端只回成员划分；派生量由端上唯一同源装配按规范化成员序重算；一致性由真实分区差分测试锁定（不再声称「零差异」）。
/// 云端只做 O(n²) 贪心；质检门通过超大 `nnCosMinSize` 关掉，确保返回 prune 前分区。
/// 默认端点由 AppSecrets.fcClusterUrl 配置（2026-11-19）；仅当 secrets 留空串
/// （逃生口）或本地模式 isLocal 门拦截时，recluster() 云端分支才不可达。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';
import 'cluster_controller.dart';
import 'domain_cluster_radius_gate.dart';

/// 内联请求体未压缩 JSON 的硬上限（30 MiB）。仅此一处常量，压缩体不设门。
const int kFcInlineUncompressedMaxBytes = 30 * 1024 * 1024;

/// 内联体超限时抛出的专用异常：只携带纯数值诊断，不含 id/URL/token。
class FcInlineTooLargeException extends HttpException {
  const FcInlineTooLargeException(
    super.message, {
    super.uri,
    required this.compressedBytes,
    required this.uncompressedBytes,
    required this.missingLowerBound,
    required this.total,
    required this.percentLowerBound,
  });

  final int compressedBytes;
  final int uncompressedBytes;
  final int missingLowerBound;
  final int total;
  final int percentLowerBound;

  @override
  String toString() => message;
}

/// 唯一门：未压缩体字节数严格大于上限立即抛专用异常；压缩体仅随异常上报。
void guardFcPullBody({
  required Uint8List compressed,
  required int uncompressed,
  required int missingLowerBound,
  required int total,
  required int percentLowerBound,
  int maxUncompressedBytes = kFcInlineUncompressedMaxBytes,
}) {
  if (uncompressed > maxUncompressedBytes) {
    throw FcInlineTooLargeException(
      '服务端缓存缺失过多：不少于 $missingLowerBound 张（占比不低于 $percentLowerBound%）',
      compressedBytes: compressed.length,
      uncompressedBytes: uncompressed,
      missingLowerBound: missingLowerBound,
      total: total,
      percentLowerBound: percentLowerBound,
    );
  }
}

/// 稳定 32 位 presence 指纹：只证明两次观察看到同一份 miss 名单，
/// 输入与输出都不含任何 id/路径/URL/token。
String _missPresenceHash(Iterable<String> ids) {
  var h = 0x811c9dc5;
  for (final id in ids) {
    for (final unit in id.codeUnits) {
      h = ((h ^ unit) * 0x01000193) & 0xffffffff;
    }
    h = ((h ^ 0xff) * 0x01000193) & 0xffffffff;
  }
  return h.toRadixString(16).padLeft(8, '0');
}

/// 域前缀 → 半径门接受线（T1 三档常量，唯一阈值表在 T1，此处只映射不复制数值）。
double _maxRadiusForPrefix(String prefix) => switch (prefix) {
      'd' => kDocMaxRadius,
      's' => kScreenMaxRadius,
      'c' => kVisualMaxRadius,
      _ => throw ArgumentError('未知聚类域前缀：$prefix'),
    };

/// 请求函数签名（测试注入用；生产走 [requestFcCluster]）。
/// [transport] 只为单测替换 HttpClient（flutter_test 默认拦截真实网络）。
typedef FcClusterRequest = Future<List<FcClusterPartition>> Function({
  required String url,
  required String token,
  required List<FcClusterDomain> domains,
});

/// 单次 HTTP 往返的注入面（生产=HttpClient，测试=本地 HttpServer/内存假体）。
abstract interface class FcClusterTransport {
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  });
}

class FcClusterHttpResponse {
  const FcClusterHttpResponse(this.statusCode, this.body, {this.gzipEncoded = false});

  final int statusCode;
  final Uint8List body;
  final bool gzipEncoded;
}

/// dart:io HttpClient 实现；每请求独立 client，连接不跨请求复用。
class FcClusterIoTransport implements FcClusterTransport {
  const FcClusterIoTransport();

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    // 单次 POST 一个死线（连接+响应头+响应体），不是三段各 120s；
    // 调用方按整轮剩余预算传入 timeout（见 requestFcCluster / _stage2ViaCloud），
    // FC 自己的 90s 预算会先回 503。超时抛到调用方 → 回落。
    final deadline = DateTime.now().add(timeout);
    Duration left() {
      final d = deadline.difference(DateTime.now());
      return d.isNegative ? Duration.zero : d;
    }

    try {
      final req = await client.postUrl(Uri.parse(url)).timeout(left());
      req.headers
        ..set(HttpHeaders.contentTypeHeader, 'application/json')
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
        ..set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.contentLength = body.length;
      req.add(body);
      final resp = await req.close().timeout(left());
      final raw = await resp
          .fold<List<int>>(<int>[], (a, d) => a..addAll(d))
          .timeout(left());
      return FcClusterHttpResponse(
        resp.statusCode,
        Uint8List.fromList(raw),
        gzipEncoded:
            resp.headers.value(HttpHeaders.contentEncodingHeader) == 'gzip',
      );
    } finally {
      client.close(force: true);
    }
  }
}

/// 单域上传参数（ids 顺序即端上三域的自然顺序）。
class FcClusterDomain {
  const FcClusterDomain({
    required this.prefix,
    required this.ids,
    required this.vecs,
    required this.dim,
    required this.mergeCos,
    required this.nnCosGate,
    required this.nnCosMinSize,
    this.shas,
    this.inlineVectors,
    this.sessionIds,
    this.sessionCos,
    this.sessionGapMin,
    this.mergeGuardDelta,
    this.preInlinedMemberIds,
  });

  final String prefix;
  final List<String> ids;
  final Map<String, Float32List> vecs;
  final int dim;

  /// 与 ids 逐位对齐的原图 sha256；非空任一域才启用 server-pull。
  final List<String>? shas;

  /// 服务端缓存 miss 时才附的少量完整向量（id→向量）。
  /// 只有 shas 已给出且该 sha 无可信缓存值时才需要。
  final Map<String, Float32List>? inlineVectors;
  final double mergeCos;
  final double nnCosGate;
  final int nnCosMinSize;
  final List<int?>? sessionIds;
  final double? sessionCos;
  final int? sessionGapMin;
  final double? mergeGuardDelta;

  /// 因属于 dedup_merge skip-map 成员而被预内联的 id 去重集合（只由调用方填充）。
  /// nullable 默认 null；成员有设备向量也计入缓存缺失下界。
  final Set<String>? preInlinedMemberIds;
}

/// 服务端返回的单域分区（已校验形状，成员 id 集合与请求严格一致）。
class FcClusterPartition {
  const FcClusterPartition({
    required this.prefix,
    required this.clusters,
    required this.nClusters,
    required this.nSingles,
  });

  final String prefix;

  /// 服务端编号顺序不影响一致性：派生量由端上唯一同源装配按规范化
  /// 成员序重算；clusterId 不落库，端上按自己的编号规则重编。
  final List<List<String>> clusters;
  final int nClusters;
  final int nSingles;
}

/// 构造 gzip 后的请求体；超过 [capBytes] 返回 null（调用方回落端上）。
/// 逐行 float32 原始字节进 BytesBuilder 再一次性 base64（逐行拼 base64
/// 会在 padding 处断流）。
Uint8List? buildFcClusterBody({
  required List<FcClusterDomain> domains,
  int capBytes = AppConfig.fcClusterMaxBodyBytes,
  bool pull = false,
}) {
  if (pull) return buildFcPullBody(domains: domains);
  final built = buildFcClusterBodyWithSizes(
    domains: domains,
    capBytes: capBytes,
    missingLowerBound: 0,
    total: 0,
    percentLowerBound: 0,
  );
  return built.compressed.length > capBytes ? null : built.compressed;
}

/// full-body 同载荷 sizes 版本：body 与 [buildFcClusterBody] 逐字节一致，
/// 额外返回未压缩 JSON UTF-8 字节数；三个数值参数只透传给调用方门/异常。
({Uint8List compressed, int uncompressed}) buildFcClusterBodyWithSizes({
  required List<FcClusterDomain> domains,
  required int capBytes,
  required int missingLowerBound,
  required int total,
  required int percentLowerBound,
}) {
  final domainsJson = <Map<String, Object?>>[];
  for (final d in domains) {
    final vecBytes = BytesBuilder(copy: false);
    for (final id in d.ids) {
      final v = d.vecs[id];
      if (v == null || v.length != d.dim) {
        throw StateError('聚类载荷向量缺失或维度不符：$id');
      }
      vecBytes.add(v.buffer.asUint8List(v.offsetInBytes, v.lengthInBytes));
    }
    domainsJson.add(<String, Object?>{
      'prefix': d.prefix,
      'ids': d.ids,
      'dim': d.dim,
      'vec': base64.encode(vecBytes.takeBytes()),
      'mergeCos': d.mergeCos,
      'nnCosGate': d.nnCosGate,
      // 现役 app.py 的 compute_domain_emit 会先 prune 再回簇；发 n+1
      // 让它的质检门恒不触发，响应即「贪心后、prune 前」分区，prune
      // 与派生量留端上既有纯函数跑。若服务端先 prune，被剔成员另起
      // 单张簇，端上拿不到 prune 前质心/代表（实测质心差 0.029）。
      'nnCosMinSize': d.ids.length + 1,
      if (d.sessionIds != null) 'sessionIds': d.sessionIds,
      if (d.sessionCos != null) 'sessionCos': d.sessionCos,
      if (d.sessionGapMin != null) 'sessionGapMin': d.sessionGapMin,
      if (d.mergeGuardDelta != null) 'mergeGuardDelta': d.mergeGuardDelta,
    });
  }
  final raw = utf8.encode(jsonEncode({'domains': domainsJson}));
  return (compressed: Uint8List.fromList(gzip.encode(raw)), uncompressed: raw.length);
}

/// server-pull 请求体：只发 ids+sha+少量 miss inline，无 32MiB 规模墙。
/// 每域 shas 必须与 ids 等长；inlineVectors 只包含确知不可从缓存重建的 id。
Uint8List buildFcPullBody({required List<FcClusterDomain> domains}) =>
    buildFcPullBodyWithSizes(
      domains: domains,
      missingLowerBound: 0,
      total: 0,
      percentLowerBound: 0,
    ).compressed;

/// server-pull 同载荷 sizes 版本：body 与 [buildFcPullBody] 逐字节一致，
/// 额外返回未压缩 JSON UTF-8 字节数；三个数值参数只透传给调用方门/异常。
({Uint8List compressed, int uncompressed}) buildFcPullBodyWithSizes({
  required List<FcClusterDomain> domains,
  required int missingLowerBound,
  required int total,
  required int percentLowerBound,
}) {
  final domainsJson = <Map<String, Object?>>[];
  for (final d in domains) {
    final shas = d.shas;
    if (shas == null || shas.length != d.ids.length) {
      throw StateError('server-pull 域 ${d.prefix} 的 sha 数与 ids 不符');
    }
    final inline = <String, Map<String, Object?>>{};
    for (final entry in d.inlineVectors?.entries ?? const <MapEntry<String, Float32List>>[]) {
      final v = entry.value;
      if (v.length != d.dim) {
        throw StateError('server-pull inline 向量维度不符：${entry.key}');
      }
      inline[entry.key] = {
        'dim': d.dim,
        'vec': base64.encode(v.buffer.asUint8List(v.offsetInBytes, v.lengthInBytes)),
      };
    }
    domainsJson.add(<String, Object?>{
      'prefix': d.prefix,
      'ids': d.ids,
      'shas': shas,
      'dim': d.dim,
      if (inline.isNotEmpty) 'inline': inline,
      'mergeCos': d.mergeCos,
      'nnCosGate': d.nnCosGate,
      'nnCosMinSize': d.ids.length + 1,
      if (d.sessionIds != null) 'sessionIds': d.sessionIds,
      if (d.sessionCos != null) 'sessionCos': d.sessionCos,
      if (d.sessionGapMin != null) 'sessionGapMin': d.sessionGapMin,
      if (d.mergeGuardDelta != null) 'mergeGuardDelta': d.mergeGuardDelta,
    });
  }
  final raw = utf8.encode(jsonEncode({
    'pull': 'v1',
    'domains': domainsJson,
  }));
  return (compressed: Uint8List.fromList(gzip.encode(raw)), uncompressed: raw.length);
}

/// 解析并校验分区响应。任何形状/集合不符都抛 [FormatException]（触发回落）。
List<FcClusterPartition> parseFcClusterResponse(
  Map<String, Object?> json,
  List<FcClusterDomain> domains,
) {
  if (json['ok'] != true) {
    throw FormatException('云端返回未成功：${json['error'] ?? '${json['Code'] ?? '无错误码'}: ${json['Message'] ?? '无错误说明'}（RequestId=${json['RequestId'] ?? '-'}）'}（keys=${json.keys.join(',')}）');
  }
  final rawDomains = json['domains'];
  if (rawDomains is! List || rawDomains.length != domains.length) {
    throw const FormatException('云端返回域数不符');
  }
  final out = <FcClusterPartition>[];
  for (var i = 0; i < domains.length; i++) {
    final d = domains[i];
    final raw = rawDomains[i];
    if (raw is! Map || raw['prefix'] != d.prefix) {
      throw const FormatException('云端返回域序或前缀不符');
    }
    final clustersRaw = raw['clusters'];
    if (clustersRaw is! List) throw const FormatException('云端返回簇列表缺失');
    final clusters = <List<String>>[];
    final seen = <String>{};
    for (final c in clustersRaw) {
      if (c is! Map || c['members'] is! List || c['clusterId'] is! String) {
        throw const FormatException('云端返回簇成员形状错误');
      }
      final members = <String>[];
      for (final pid in c['members'] as List) {
        if (pid is! String || !seen.add(pid)) {
          throw const FormatException('云端返回成员重复或非字符串');
        }
        members.add(pid);
      }
      if (members.isEmpty) {
        throw const FormatException('云端返回空簇');
      }
      clusters.add(members);
    }
    final expected = d.ids.toSet();
    if (seen.length != d.ids.length || !seen.containsAll(expected)) {
      throw const FormatException('云端返回成员集合与请求不符');
    }
    final nClusters = raw['nClusters'];
    final nSingles = raw['nSingles'];
    if (nClusters is! int ||
        nSingles is! int ||
        nClusters != clusters.length ||
        nSingles != clusters.where((m) => m.length == 1).length) {
      throw const FormatException('云端返回簇数或单张数不符');
    }
    out.add(FcClusterPartition(
      prefix: d.prefix,
      clusters: clusters,
      nClusters: nClusters,
      nSingles: nSingles,
    ));
  }
  return out;
}

/// 端上用唯一同源装配重算派生量：云端只给「贪心后、prune 前」的分区，
/// 成员序按域输入 ids 规范化后，质心/代表/memberCos 与本机重聚走同一段
/// 纯函数。一致性由真实分区差分测试锁定，不声称「零差异」是结构保证。
/// 纯计算、无 db/SP/平台通道，可放进 Isolate.run。
/// 单域装配转发目标（测试注入用；生产=真实 [computeDomainEmitFromPartition]）。
typedef DomainEmitFn = DomainEmitResult Function({
  required String prefix,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required double nnCosGate,
  required int nnCosMinSize,
  required double mergeCos,
  required List<int?>? sessionIds,
  required double maxRadius,
  required DomainPartition partition,
});

/// 生产默认装配：直接走真实同源装配，禁止参数收敛 shim——
/// mergeCos/sessionIds/maxRadius 必须原样到达 computeDomainEmitFromPartition
/// （T6 在该函数接门后即自动生效；丢参会让云端支路永远不过宽度门）。
DomainEmitResult _defaultDomainEmit({
  required String prefix,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required double nnCosGate,
  required int nnCosMinSize,
  required double mergeCos,
  required List<int?>? sessionIds,
  required double maxRadius,
  required DomainPartition partition,
}) =>
    computeDomainEmitFromPartition(
      prefix: prefix,
      ids: ids,
      vecs: vecs,
      nnCosGate: nnCosGate,
      nnCosMinSize: nnCosMinSize,
      mergeCos: mergeCos,
      sessionIds: sessionIds,
      maxRadius: maxRadius,
      partition: partition,
    );

@visibleForTesting
DomainEmitResult emitFromPartition({
  required FcClusterPartition partition,
  required List<String> ids,
  required Map<String, Float32List> vecs,
  required double nnCosGate,
  required int nnCosMinSize,
  required double mergeCos,
  List<int?>? sessionIds,
  DomainEmitFn emit = _defaultDomainEmit,
}) =>
    emit(
      prefix: partition.prefix,
      ids: ids,
      vecs: vecs,
      nnCosGate: nnCosGate,
      nnCosMinSize: nnCosMinSize,
      mergeCos: mergeCos,
      sessionIds: sessionIds,
      maxRadius: _maxRadiusForPrefix(partition.prefix),
      partition: partition.clusters,
    );

/// 端点归一：配置值可为裸域名，或带 /cluster、/neardup 的完整路径；
/// 两条路由共用同一 origin（此前 /cluster 原样透传、/neardup 追加路径，形状要求互斥）。
/// 仅剥末尾路由段，保留其前的路径前缀；/clusterism 之类不算路由后缀。
String fcRouteUrl(String base, String route) {
  final trimmed = base.replaceFirst(RegExp(r'/+$'), '');
  final noRoute = trimmed.replaceFirst(RegExp(r'/(cluster|neardup)$'), '');
  return '$noRoute/$route';
}

/// 一次 POST；server-pull 可用时先发 pull 请求，旧服务端 400 才回退一次
/// 旧 full-vector body（超限仍走调用方本机回落）。其余失败原样抛出。
Future<List<FcClusterPartition>> requestFcCluster({
  required String url,
  required String token,
  required List<FcClusterDomain> domains,
  Duration timeout = const Duration(seconds: AppConfig.fcClusterTimeoutSec),
  int capBytes = AppConfig.fcClusterMaxBodyBytes,
  bool serverPull = AppConfig.fcClusterServerPull,
  FcClusterTransport transport = const FcClusterIoTransport(),
}) async {
  final canPull = serverPull &&
      domains.isNotEmpty &&
      domains.every((d) => d.shas != null && d.shas!.length == d.ids.length);
  // 零 sha/全 miss 时新路 inline 会退化成与旧路等价的完整向量；
  // 这时直接走旧 body（保留 32MiB 兼容门），无行为悬崖。
  final needsFullInline = domains.every((d) {
    final shas = d.shas;
    return shas == null ||
        shas.isEmpty ||
        shas.every((sha) => sha.isEmpty) ||
        (d.inlineVectors?.length ?? 0) >= d.ids.length;
  });
  final usePull = canPull && !needsFullInline;
  // 本请求已知服务端缓存不可重建的 id：pre-inline 成员 + 服务端已回报 miss。
  // 空 sha 无向量在下方预内联循环先抛既有 HttpException，不入 body/门。
  final knownMissingIds = <String>{
    for (final d in domains) ...?d.preInlinedMemberIds,
  };
  final totalIds = domains.fold<int>(0, (sum, d) => sum + d.ids.length);
  int n() => knownMissingIds.length;
  int m() => totalIds == 0 ? 0 : (n() * 100) ~/ totalIds;
  void guard(Uint8List compressed, int uncompressed) => guardFcPullBody(
        compressed: compressed,
        uncompressed: uncompressed,
        missingLowerBound: n(),
        total: totalIds,
        percentLowerBound: m(),
      );
  Uint8List? body;
  // ponytail: 空 sha 的 id 服务端无法从 OSS 缓存重建，首轮就带端上向量；
  // 本批只补空 sha（不改 sha 命中即信的既有口径），分块协议未决。
  final inlineOf = <String, Map<String, Float32List>>{
    for (final d in domains) d.prefix: <String, Float32List>{...?d.inlineVectors},
  };
  for (final d in domains) {
    final shas = d.shas;
    if (shas == null) continue;
    for (var i = 0; i < d.ids.length; i++) {
      if (shas[i].isNotEmpty) continue;
      final id = d.ids[i];
      final v = d.vecs[id];
      if (v == null || v.length != d.dim) {
        throw HttpException('聚类空 sha 缺端上向量：$id');
      }
      inlineOf.putIfAbsent(d.prefix, () => {})[id] = v;
    }
  }
  final firstDomains = usePull
      ? [
          for (final d in domains)
            FcClusterDomain(
              prefix: d.prefix,
              ids: d.ids,
              vecs: d.vecs,
              dim: d.dim,
              mergeCos: d.mergeCos,
              nnCosGate: d.nnCosGate,
              nnCosMinSize: d.nnCosMinSize,
              shas: d.shas,
              inlineVectors: inlineOf[d.prefix],
              sessionIds: d.sessionIds,
              sessionCos: d.sessionCos,
              sessionGapMin: d.sessionGapMin,
              mergeGuardDelta: d.mergeGuardDelta,
              preInlinedMemberIds: d.preInlinedMemberIds,
            )
        ]
      : domains;
  final firstSizes = usePull
      ? buildFcPullBodyWithSizes(
          domains: firstDomains,
          missingLowerBound: n(),
          total: totalIds,
          percentLowerBound: m())
      : buildFcClusterBodyWithSizes(
          domains: domains,
          capBytes: capBytes,
          missingLowerBound: n(),
          total: totalIds,
          percentLowerBound: m());
  guard(firstSizes.compressed, firstSizes.uncompressed);
  if (firstSizes.compressed.length > capBytes) {
    throw StateError('聚类载荷超过 $capBytes 字节，改用本机重聚');
  }
  body = firstSizes.compressed;
  final pullAttempt = usePull;
  final endpoint = fcRouteUrl(url, 'cluster');
  debugPrint('[fc-cluster] POST url=$endpoint body=${body.length}B'
      ' ${pullAttempt ? 'pull=v1' : 'full'}');
  // F-4: 一次调用一个死线；每次 POST 只拿剩余预算，防止 miss 多轮把按请求
  // 的 300s 逐步叠成 1800s（IO transport 的单请求 deadline 语义见其注释）。
  final roundDeadline = DateTime.now().add(timeout);
  Duration remaining() {
    final left = roundDeadline.difference(DateTime.now());
    if (left <= Duration.zero) {
      throw TimeoutException('云端聚类整轮超时');
    }
    return left;
  }

  var resp = await transport.post(
      url: endpoint, token: token, body: body, timeout: remaining());
  if (pullAttempt && resp.statusCode == HttpStatus.badRequest) {
    if (_isLegacyPull400(resp.body)) {
      // 旧服务端不认 pull:'v1'（缺 vec）→ 只回退一次；其它 400 是真实参数
      // 错误，原样抛给调用方回落本机，禁止用回退掩盖真错。
      debugPrint('[fc-cluster] pull 不被服务端识别（400），回退旧 full body 一次');
      final legacySizes = buildFcClusterBodyWithSizes(
        domains: domains,
        capBytes: capBytes,
        missingLowerBound: n(),
        total: totalIds,
        percentLowerBound: m());
      guard(legacySizes.compressed, legacySizes.uncompressed);
      if (legacySizes.compressed.length > capBytes) {
        throw StateError('回退旧 body 超过 $capBytes 字节，改用本机重聚');
      }
      body = legacySizes.compressed;
      resp = await transport.post(
          url: endpoint, token: token, body: body, timeout: remaining());
    } else if (_pullCacheMiss(resp.body) != null) {
      // 服务端 400 miss：按域补 inline 后重发（上限 5 轮）。服务端一次只回
      // 一个域的 miss，名单数量不可跨域比较（无前缀响应更无法归给某个域），
      // 因此进展定义为「名单里至少有一个 id 尚未补进其归属域的 inline」。
      // 若名单里的 id 全已补传，重发同样的向量没有意义，立即停。
      // 归属判定：有 prefix 时即为该域；无 prefix 时按各域 ids 成员资格定位
      // （每个 id 恰属一个域），不得用 vecs 表反查——跨域 vecs 表可能含同 id
      // 的异维向量，反查会污染其它域的 inline 并整轮维度不符。
      // needsFullInline 只看 sha 是否为空 / inline 覆盖率，不代表 OSS 有
      // 向量缓存——本地模式库照样会进下面的 miss 恢复循环。
      for (var round = 0; round < 5; round++) {
        final miss = _pullCacheMiss(resp.body);
        if (miss == null) break;
        final ids = miss.ids;
        if (round == 0) {
          final preInlined = <String>{
            for (final d in firstDomains) ...?d.preInlinedMemberIds,
          };
          final intersection = ids.where(preInlined.contains).length;
          debugPrint('[fc-cluster] first cache miss: missCount=${ids.length}'
              ' preInlinedMissIntersection=$intersection'
              ' preInlinedCount=${preInlined.length}'
              ' missPresenceHash=${_missPresenceHash(ids)}');
        }
        knownMissingIds.addAll(ids);
        if (ids.isEmpty) {
          throw HttpException('云端聚类缓存 miss 名单不再缩短（第 ${round + 1} 轮）');
        }
        // 无前缀旧服务端：一次 miss 可混多个域，按 ids 成员资格建归属表。
        final ownerOf = miss.prefix == null
            ? <String, FcClusterDomain>{
                for (final d in domains)
                  for (final id in d.ids) id: d,
              }
            : <String, FcClusterDomain>{};
        final prefix = miss.prefix;
        final target = prefix == null
            ? null
            : domains.where((d) => d.prefix == prefix).firstOrNull;
        final added = <String, Map<String, Float32List>>{};
        for (final id in ids) {
          final owner = ownerOf[id] ?? target;
          if (owner == null) {
            throw HttpException('云端聚类缓存 miss 的 id 无端上向量：$id');
          }
          final v = owner.vecs[id];
          if (v == null || v.length != owner.dim) {
            throw HttpException('云端聚类缓存 miss 的 id 无端上向量：$id');
          }
          if (!(inlineOf[owner.prefix]?.containsKey(id) ?? false)) {
            added.putIfAbsent(owner.prefix, () => {})[id] = v;
          }
        }
        if (added.isEmpty) {
          throw HttpException('云端聚类缓存 miss 名单不再缩短（第 ${round + 1} 轮，${ids.length} 个均已补传）');
        }
        for (final entry in added.entries) {
          inlineOf[entry.key] = {...?inlineOf[entry.key], ...entry.value};
        }
        final retry = domains
            .map((d) => FcClusterDomain(
                  prefix: d.prefix,
                  ids: d.ids,
                  vecs: d.vecs,
                  dim: d.dim,
                  mergeCos: d.mergeCos,
                  nnCosGate: d.nnCosGate,
                  nnCosMinSize: d.nnCosMinSize,
                  shas: d.shas,
                  inlineVectors: inlineOf[d.prefix],
                  sessionIds: d.sessionIds,
                  sessionCos: d.sessionCos,
                  sessionGapMin: d.sessionGapMin,
                  mergeGuardDelta: d.mergeGuardDelta,
                  preInlinedMemberIds: d.preInlinedMemberIds,
                ))
            .toList();
        final retrySizes = buildFcPullBodyWithSizes(
          domains: retry,
          missingLowerBound: n(),
          total: totalIds,
          percentLowerBound: m());
        guard(retrySizes.compressed, retrySizes.uncompressed);
        body = retrySizes.compressed;
        debugPrint('[fc-cluster] cache miss ${ids.length} ids，第 ${round + 1} 轮补 inline 重发');
        resp = await transport.post(
            url: endpoint, token: token, body: body, timeout: remaining());
        if (resp.statusCode != HttpStatus.badRequest) break;
      }
      if (resp.statusCode == HttpStatus.badRequest && _pullCacheMiss(resp.body) != null) {
        throw const HttpException('云端聚类缓存 miss 超过 5 轮，改用本机重聚');
      }
    }
  }
  if (resp.statusCode != HttpStatus.ok) {
    final uri = Uri.tryParse(endpoint);
    final hostPath = uri != null ? '${uri.host}${uri.path}' : endpoint;
    final snippet = utf8.decode(resp.body, allowMalformed: true)
        .replaceAll(RegExp(r'[\r\n]'), ' ');
    final tail = snippet.length > 200 ? snippet.substring(0, 200) : snippet;
    throw HttpException('云端聚类 HTTP ${resp.statusCode} ($hostPath) body=$tail');
  }
  final bytes = resp.gzipEncoded && _isGzip(resp.body)
      ? gzip.decode(resp.body)
      : resp.body;
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('云端返回不是 JSON 对象');
  }
  return parseFcClusterResponse(decoded, domains);
}

/// gzip 魔数判别：dart:io HttpClient 在 Content-Encoding:gzip 时会自己
/// 解压（responseCompression 默认 true），但保留响应头；注入式 transport
/// 可能给未解压的原始字节。两种形态都接。
bool _isGzip(List<int> b) =>
    b.length >= 2 && b[0] == 0x1f && b[1] == 0x8b;

/// 旧 server-pull 判别：400 body 必须是现役 schema 的「vec 缺失」签名，
/// 且 **不是** 新服务端返回的带 pull 指纹错误，避免把参数错当能力不支持。
bool _isLegacyPull400(Uint8List body) {
  final text = utf8.decode(body, allowMalformed: true);
  return text.contains("vec must be base64 string") &&
      !text.contains('pull=v1') &&
      !text.contains('unknown field');
}

/// 新服务端 400 cache-miss 签名 → (missing ids, 可选域前缀)；
/// 解析失败/空名单之外的一切畸形体都当「非 miss」交调用方回落。
({List<String> ids, String? prefix})? _pullCacheMiss(Uint8List body) {
  final text = utf8.decode(body, allowMalformed: true);
  if (!text.contains('pull cache miss')) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    throw HttpException('云端聚类 cache-miss 响应 JSON 畸形');
  }
  if (decoded is! Map<String, Object?>) {
    throw HttpException('云端聚类 cache-miss 响应不是 JSON 对象');
  }
  final raw = decoded['missing'];
  if (raw is! List || raw.isEmpty || raw.any((e) => e is! String)) {
    throw HttpException('云端聚类 cache-miss missing 名单缺失或非法');
  }
  final prefix = decoded['prefix'];
  return (ids: raw.cast<String>(), prefix: prefix is String ? prefix : null);
}

/// 三个域的派生量装配顺序恒 d→s→c，与 computeClusters 一致。
ClusterComputeResult assembleFcClusterResult({
  required List<FcClusterPartition> partitions,
  required List<FcClusterDomain> domains,
  DomainEmitFn emit = _defaultDomainEmit,
}) {
  final emits = <DomainEmitResult>[];
  for (var i = 0; i < domains.length; i++) {
    final d = domains[i];
    emits.add(emitFromPartition(
      partition: partitions[i],
      ids: d.ids,
      vecs: d.vecs,
      nnCosGate: d.nnCosGate,
      nnCosMinSize: d.nnCosMinSize,
      mergeCos: d.mergeCos,
      sessionIds: d.sessionIds,
      emit: emit,
    ));
  }
  return ClusterComputeResult(
    rows: [for (final e in emits) ...e.rows],
    reps: {for (final e in emits) ...e.reps},
    nClusters: [for (final e in emits) e.nClusters],
    nSingles: [for (final e in emits) e.nSingles],
    radiusAudit: [for (final e in emits) e.radiusAudit],
  );
}


// ---- A3: dedup2 全对余弦上云（/neardup sibling 路由，F 道只做传输半边）------

/// 近重复请求参数（阈值由端上 AppConfig.dedupCosMin 单真源注入，
/// 服务端不得自带阈值）。ids/shas 必须逐位对齐。
class FcNearDupRequest {
  const FcNearDupRequest({
    required this.ids,
    required this.shas,
    required this.cosMin,
    this.inlineVectors = const {},
  });

  final List<String> ids;
  final List<String> shas;
  final double cosMin;
  final Map<String, Float32List> inlineVectors;
}

/// 构造 gzip 后的 /neardup 请求体：只有 ids+sha+阈值+少量 miss inline；
/// 分块由服务端内部处理，无请求体规模墙。
Uint8List buildNearDupBody(FcNearDupRequest req) {
  if (req.shas.length != req.ids.length) {
    throw StateError('近重复请求 sha 数与 ids 不符');
  }
  if (!(req.cosMin > 0 && req.cosMin <= 1)) {
    throw StateError('近重复阈值必须在 (0,1]：${req.cosMin}');
  }
  final inline = <String, Map<String, Object?>>{};
  for (final entry in req.inlineVectors.entries) {
    final v = entry.value;
    inline[entry.key] = {
      'dim': v.length,
      'vec': base64.encode(v.buffer.asUint8List(v.offsetInBytes, v.lengthInBytes)),
    };
  }
  return Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode({
    'ids': req.ids,
    'shas': req.shas,
    'cosMin': req.cosMin,
    if (inline.isNotEmpty) 'inline': inline,
  }))));
}

/// 解析 /neardup 响应。只接受成对字符串与完整 id 集合校验；
/// 代表选择/skip 合并仍走端上既有纯函数，服务器绝不写库。
List<(String, String)> parseNearDupResponse(
  Map<String, Object?> json,
  FcNearDupRequest req,
) {
  if (json['ok'] != true) {
    throw FormatException('近重复云端返回未成功：${json['error'] ?? '无错误说明'}');
  }
  final raw = json['pairs'];
  if (raw is! List) throw const FormatException('近重复返回 pairs 缺失');
  final known = req.ids.toSet();
  final pairs = <(String, String)>[];
  final seen = <String>{};
  for (final e in raw) {
    if (e is! List || e.length != 2 || e[0] is! String || e[1] is! String) {
      throw const FormatException('近重复 pair 形状错误');
    }
    final a = e[0] as String;
    final b = e[1] as String;
    if (a == b || !known.contains(a) || !known.contains(b)) {
      throw const FormatException('近重复 pair id 非法');
    }
    final key = a.compareTo(b) <= 0 ? '$a|$b' : '$b|$a';
    if (seen.add(key)) pairs.add((a, b));
  }
  return pairs;
}
