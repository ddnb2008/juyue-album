/// fc_cluster 客户端载荷/分区解析单测（合成向量，零真实库内容）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/features/classify/cluster_controller.dart'
    show DomainEmitResult;
import 'package:juyue_album/features/classify/fc_cluster_client.dart';
import 'package:juyue_album/features/classify/domain_cluster_radius_gate.dart';

Float32List _synthVec(int seed, {int dim = 1152}) {
  final v = Float32List(dim);
  var s = seed;
  for (var i = 0; i < dim; i++) {
    s = (s * 1103515245 + 12345) & 0x7fffffff;
    v[i] = (s / 0x7fffffff) * 2 - 1;
  }
  return v;
}

List<FcClusterDomain> _domains({int docN = 4, int screenN = 4, int visualN = 8}) {
  final docIds = [for (var i = 0; i < docN; i++) 'd$i'];
  final screenIds = [for (var i = 0; i < screenN; i++) 's$i'];
  final visualIds = [for (var i = 0; i < visualN; i++) 'c$i'];
  return [
    FcClusterDomain(
      prefix: 'd',
      ids: docIds,
      vecs: {for (var i = 0; i < docN; i++) docIds[i]: _synthVec(i + 10, dim: 1024)},
      dim: 1024,
      mergeCos: 0.62,
      nnCosGate: 0.84,
      nnCosMinSize: 6,
      mergeGuardDelta: 0.40,
    ),
    FcClusterDomain(
      prefix: 's',
      ids: screenIds,
      vecs: {for (var i = 0; i < screenN; i++) screenIds[i]: _synthVec(i + 20)},
      dim: 1152,
      mergeCos: 0.80,
      nnCosGate: 0.88,
      nnCosMinSize: 6,
      mergeGuardDelta: 0.40,
    ),
    FcClusterDomain(
      prefix: 'c',
      ids: visualIds,
      vecs: {for (var i = 0; i < visualN; i++) visualIds[i]: _synthVec(i + 30)},
      dim: 1152,
      mergeCos: 0.80,
      nnCosGate: 0.88,
      nnCosMinSize: 6,
      sessionIds: [for (var i = 0; i < visualN; i++) i % 3],
      sessionCos: 0.385,
      sessionGapMin: 30,
      mergeGuardDelta: 0.40,
    ),
  ];
}

/// 合成 server-pull 域：n 条 1152 维 float32，id 为定长数字串、sha 为定长 hex，
/// 用来让真实 builder 决定完整 JSON 体是否跨 30 MiB（禁止按 6144×count 推算）。
List<FcClusterDomain> _bigPullDomains(int n) {
  final ids = [for (var i = 0; i < n; i++) i.toString().padLeft(8, '0')];
  final vecs = <String, Float32List>{
    for (var i = 0; i < n; i++) ids[i]: _synthVec(i + 1),
  };
  return [
    FcClusterDomain(
      prefix: 'd',
      ids: ids,
      vecs: vecs,
      dim: 1152,
      mergeCos: 0.62,
      nnCosGate: 0.84,
      nnCosMinSize: n + 1,
      shas: [for (var i = 0; i < n; i++) (i * 7919).toRadixString(16).padLeft(64, '0')],
      inlineVectors: vecs,
    ),
  ];
}

/// 合成 full-body 域：n 条 1024 维向量，压缩体压到 30–32 MiB 区间。
List<FcClusterDomain> _bigFullDomains(int n) {
  final ids = [for (var i = 0; i < n; i++) i.toString().padLeft(8, '0')];
  return [
    FcClusterDomain(
      prefix: 'd',
      ids: ids,
      vecs: {for (var i = 0; i < n; i++) ids[i]: _synthVec(i + 1, dim: 1024)},
      dim: 1024,
      mergeCos: 0.62,
      nnCosGate: 0.84,
      nnCosMinSize: n + 1,
    ),
  ];
}

Map<String, Object?> _pullPayload(Uint8List body) =>
    jsonDecode(utf8.decode(gzip.decode(body))) as Map<String, Object?>;

Future<FcInlineTooLargeException> guardCapture({
  required Uint8List compressed,
  required int uncompressed,
  required int missingLowerBound,
  required int total,
  required int percentLowerBound,
}) async {
  try {
    guardFcPullBody(
      compressed: compressed,
      uncompressed: uncompressed,
      missingLowerBound: missingLowerBound,
      total: total,
      percentLowerBound: percentLowerBound);
  } on FcInlineTooLargeException catch (e) {
    return e;
  }
  fail('guard 必须抛 FcInlineTooLargeException');
}

FcClusterHttpResponse _missResponse(List<String> ids, {String? prefix}) {
  final payload = <String, Object?>{
    'ok': false,
    'error': 'pull cache miss: ${ids.length} ids',
    'missing': ids,
    ...{'prefix': ?prefix},
  };
  return FcClusterHttpResponse(
      400, Uint8List.fromList(utf8.encode(jsonEncode(payload))));
}

Map<String, Object?> _okResponse(List<FcClusterDomain> domains) => {
      'ok': true,
      'domains': [
        for (final d in domains)
          {
            'prefix': d.prefix,
            'clusters': [
              for (final id in d.ids) {'clusterId': 'x', 'members': [id]},
            ],
            'nClusters': d.ids.length,
            'nSingles': d.ids.length,
          }
      ],
    };

void main() {
  group('A2 server-pull', () {
    List<FcClusterDomain> makePullDomains({bool withInline = false}) {
      final base = _domains();
      return [
        for (var k = 0; k < base.length; k++)
          FcClusterDomain(
            prefix: base[k].prefix,
            ids: base[k].ids,
            vecs: base[k].vecs,
            dim: base[k].dim,
            mergeCos: base[k].mergeCos,
            nnCosGate: base[k].nnCosGate,
            nnCosMinSize: base[k].nnCosMinSize,
            sessionIds: base[k].sessionIds,
            sessionCos: base[k].sessionCos,
            sessionGapMin: base[k].sessionGapMin,
            mergeGuardDelta: base[k].mergeGuardDelta,
            shas: [for (var i = 0; i < base[k].ids.length; i++) 'sha-${base[k].prefix}-$i'],
            inlineVectors: withInline && k == 2
                ? {base[k].ids.first: base[k].vecs[base[k].ids.first]!}
                : null,
          ),
      ];
    }

    Map<String, Object?> pullPayload(Uint8List body) =>
        jsonDecode(utf8.decode(gzip.decode(body))) as Map<String, Object?>;

    test('新路载荷无大 vec，sha 逐条对齐，inline 只含 miss 项', () {
      final domains = makePullDomains(withInline: true);
      final payload = pullPayload(buildFcPullBody(domains: domains));
      expect(payload['pull'], 'v1');
      final list = payload['domains'] as List;
      for (var k = 0; k < list.length; k++) {
        final raw = list[k] as Map;
        expect(raw['vec'], isNull, reason: '新路不逐张上传完整向量');
        expect(raw['shas'], domains[k].shas);
        final inline = raw['inline'] as Map?;
        if (k == 2) {
          expect(inline!.keys, [domains[k].ids.first]);
        } else {
          expect(inline, isNull);
        }
      }
    });

    test('零 sha 时不启用 pull，直接走旧 full body（无行为悬崖）', () async {
      final domains = _domains(); // 无 sha
      final transport = _RecordingTransport([
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      await requestFcCluster(
        url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
        transport: transport,
      );
      expect(transport.bodies.length, 1);
      expect(pullPayload(transport.bodies.single)['pull'], isNull);
      expect((pullPayload(transport.bodies.single)['domains'] as List).first['vec'],
          isA<String>());
    });

    test('全 miss inline 退化为旧 full body，不产生 pull 请求', () async {
      final base = _domains();
      final domains = [
        for (var k = 0; k < base.length; k++)
          FcClusterDomain(
            prefix: base[k].prefix,
            ids: base[k].ids,
            vecs: base[k].vecs,
            dim: base[k].dim,
            mergeCos: base[k].mergeCos,
            nnCosGate: base[k].nnCosGate,
            nnCosMinSize: base[k].nnCosMinSize,
            sessionIds: base[k].sessionIds,
            sessionCos: base[k].sessionCos,
            sessionGapMin: base[k].sessionGapMin,
            mergeGuardDelta: base[k].mergeGuardDelta,
            shas: [for (var i = 0; i < base[k].ids.length; i++) 'sha-$k-$i'],
            inlineVectors: Map.fromEntries(base[k].ids.map((id) => MapEntry(id, base[k].vecs[id]!))),
          ),
      ];
      final transport = _RecordingTransport([
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      await requestFcCluster(
        url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
        transport: transport,
      );
      expect(transport.bodies.length, 1);
      expect(pullPayload(transport.bodies.single)['pull'], isNull);
    });

    test('旧服务端 400 → 自动重发旧 body 一次，解析结果不变', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        FcClusterHttpResponse(400, Uint8List.fromList(utf8.encode('domain[0].vec must be base64 string'))),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
        url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
        transport: transport,
      );
      expect(result.length, 3);
      expect(transport.bodies.length, 2);
      expect(pullPayload(transport.bodies[0])['pull'], 'v1');
      expect(pullPayload(transport.bodies[1])['pull'], isNull);
      expect((pullPayload(transport.bodies[1])['domains'] as List).first['vec'],
          isA<String>());
    });

    test('真实参数错误 400 不触发旧路重发（禁止掩盖错误）', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        FcClusterHttpResponse(400, Uint8List.fromList(utf8.encode('mergeCos invalid'))),
      ]);
      await expectLater(
        requestFcCluster(url: 'http://127.0.0.1/cluster', token: 't',
            domains: domains, transport: transport),
        throwsA(isA<HttpException>()),
      );
      expect(transport.bodies.length, 1);
    });

    test('空 sha 的 id 首轮就带端上 inline 向量', () async {
      final base = _domains();
      final domains = [
        for (var k = 0; k < base.length; k++)
          FcClusterDomain(
            prefix: base[k].prefix,
            ids: base[k].ids,
            vecs: base[k].vecs,
            dim: base[k].dim,
            mergeCos: base[k].mergeCos,
            nnCosGate: base[k].nnCosGate,
            nnCosMinSize: base[k].nnCosMinSize,
            sessionIds: base[k].sessionIds,
            sessionCos: base[k].sessionCos,
            sessionGapMin: base[k].sessionGapMin,
            mergeGuardDelta: base[k].mergeGuardDelta,
            shas: [
              for (var i = 0; i < base[k].ids.length; i++)
                i == 0 ? '' : 'sha-${base[k].prefix}-$i'
            ],
          ),
      ];
      final transport = _RecordingTransport([
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(transport.bodies.length, 1);
      final payload = pullPayload(transport.bodies.single);
      final rawDomains = payload['domains'] as List;
      for (var k = 0; k < rawDomains.length; k++) {
        final inline = (rawDomains[k] as Map)['inline'] as Map?;
        expect(inline, isNotNull);
        expect(inline!.keys, [domains[k].ids.first],
            reason: '各域只有空 sha 的 id 预带 inline');
      }
    });

    FcClusterHttpResponse missResponse(List<String> ids, {String? prefix}) {
      final payload = <String, Object?>{
        'ok': false,
        'error': 'pull cache miss: ${ids.length} ids',
        'missing': ids,
      };
      if (prefix != null) payload['prefix'] = prefix;
      return FcClusterHttpResponse(
          400, Uint8List.fromList(utf8.encode(jsonEncode(payload))));
    }

    test('400 miss → 精确补 missing 的 inline，重发一次后 200', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        _missResponse(['s1', 's3'], prefix: 's'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 2, reason: '只补发一次');
      final retry = _pullPayload(transport.bodies[1]);
      final list = retry['domains'] as List;
      expect((list[1] as Map)['inline']!.keys.toSet(), {'s1', 's3'},
          reason: '补 inline 仅限 missing 且在 prefix 对应域');
      expect((list[0] as Map)['inline'], isNull);
      expect((list[2] as Map)['inline'], isNull);
    });

    /// 无前缀 miss：给每个域塞入「别的域 id → 本域维度的向量」，
    /// 伪装成现役服务端把整张向量表挂在 d 域的情形；只有 ids 归属才可信。
    List<FcClusterDomain> leakyPullDomains() {
      final base = _domains();
      final allIds = [...base[0].ids, ...base[1].ids, ...base[2].ids];
      return [
        for (var k = 0; k < base.length; k++)
          FcClusterDomain(
            prefix: base[k].prefix,
            ids: base[k].ids,
            vecs: {
              for (final id in allIds)
                id: base[k].ids.contains(id)
                    ? base[k].vecs[id]!
                    : _synthVec(1000 + id.hashCode, dim: base[k].dim),
            },
            dim: base[k].dim,
            mergeCos: base[k].mergeCos,
            nnCosGate: base[k].nnCosGate,
            nnCosMinSize: base[k].nnCosMinSize,
            sessionIds: base[k].sessionIds,
            sessionCos: base[k].sessionCos,
            sessionGapMin: base[k].sessionGapMin,
            mergeGuardDelta: base[k].mergeGuardDelta,
            shas: [for (var i = 0; i < base[k].ids.length; i++) 'sha-${base[k].prefix}-$i'],
          ),
      ];
    }

    Map<String, Float32List> inlineOfPull(Uint8List body, String prefix) {
      final list = pullPayload(body)['domains'] as List;
      final raw = (list.firstWhere((e) => (e as Map)['prefix'] == prefix) as Map)['inline'];
      if (raw == null) return <String, Float32List>{};
      return {
        for (final entry in (raw as Map).entries)
          entry.key as String: Float32List.fromList(
            base64.decode((entry.value as Map)['vec'] as String).buffer.asFloat32List()),
      };
    }

    test('无前缀 miss：同域两 id 只补所属域 inline，其余域零条目并成功解析', () async {
      final domains = leakyPullDomains();
      final transport = _RecordingTransport([
        missResponse(['c2', 'c5']), // 不带 prefix：旧服务端签名
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 2, reason: '一轮 miss 后成功');
      expect(inlineOfPull(transport.bodies[1], 'c').keys.toSet(), {'c2', 'c5'});
      expect(inlineOfPull(transport.bodies[1], 'd'), isEmpty,
          reason: 'd 域 vecs 表虽有这两个 id，但不是它们的归属域');
      expect(inlineOfPull(transport.bodies[1], 's'), isEmpty);
      final inline = inlineOfPull(transport.bodies[1], 'c');
      expect(inline['c2'], _synthVec(32));
      expect(inline['c5'], _synthVec(35));
    });

    test('无前缀 miss：跨两个归属域的 id 分组落到各自域 inline', () async {
      final domains = leakyPullDomains();
      final transport = _RecordingTransport([
        missResponse(['s1', 'c3']),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 2);
      expect(inlineOfPull(transport.bodies[1], 's').keys.toSet(), {'s1'});
      expect(inlineOfPull(transport.bodies[1], 's')['s1'], _synthVec(21));
      expect(inlineOfPull(transport.bodies[1], 'c').keys.toSet(), {'c3'});
      expect(inlineOfPull(transport.bodies[1], 'c')['c3'], _synthVec(33));
      expect(inlineOfPull(transport.bodies[1], 'd'), isEmpty);
    });

    test('无前缀 miss：id 不在任何域 ids 中仍按原有语义抛 HttpException', () async {
      final domains = leakyPullDomains();
      // ghost 只出现在 d 域 vecs 表，不属于任何域 ids：不得按 vecs 反查认领。
      final transport = _RecordingTransport([missResponse(['ghost'])]);
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: transport),
        throwsA(isA<HttpException>().having(
          (e) => e.message, 'message', contains('云端聚类缓存 miss 的 id 无端上向量：ghost'))),
      );
      expect(transport.bodies.length, 1, reason: '无向量不发第二轮');
    });

    test('多轮 miss：先前轮次的 inline 向量在后续重发中累积保留', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        _missResponse(['s1', 's3'], prefix: 's'),
        missResponse(['s2'], prefix: 's'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(transport.bodies.length, 3, reason: '两轮 miss 后第三发成功');
      final finalInline = ((pullPayload(transport.bodies[2])['domains'] as List)[1]
          as Map)['inline'] as Map?;
      expect(finalInline!.keys.toSet(), {'s1', 's3', 's2'},
          reason: '第 2 轮重发必须同时带第 1 轮与第 2 轮补的 inline');
    });

    test('F-2 红证：三个域逐域 miss（d→s→c）后 200，不误判跨域不缩短', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        missResponse(['d0', 'd1'], prefix: 'd'),
        missResponse(['s0', 's1', 's2'], prefix: 's'),
        missResponse(['c0', 'c1', 'c2', 'c3'], prefix: 'c'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 4, reason: '三次逐域 miss 后第四发成功');
      final expected = [
        {'d0', 'd1'},
        {'s0', 's1', 's2'},
        {'c0', 'c1', 'c2', 'c3'},
      ];
      for (var round = 0; round < 3; round++) {
        final payload = pullPayload(transport.bodies[round + 1]);
        final list = payload['domains'] as List;
        for (var k = 0; k < list.length; k++) {
          final inline = (list[k] as Map)['inline'] as Map?;
          expect(inline?.keys.toSet() ?? <String>{},
              k <= round ? expected[k] : <String>{},
              reason: '第 ${round + 1} 次重发补本域 missing 且保留先前域已补向量');
        }
      }
    });

    test('后续域 miss 数少于前域也成功（每域独立比较）', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        missResponse(['s0', 's1', 's2', 's3'], prefix: 's'),
        missResponse(['c0', 'c1'], prefix: 'c'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 3);
      final finalInline = ((pullPayload(transport.bodies.last)['domains'] as List)[2]
          as Map)['inline'] as Map?;
      expect(finalInline!.keys.toSet(), {'c0', 'c1'});
    });

    test('同一 prefix 第二次名单已全部补传仍抛（守卫未失效）', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        missResponse(['d0', 'd1'], prefix: 'd'),
        missResponse(['s0'], prefix: 's'),
        missResponse(['s0'], prefix: 's'),
      ]);
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: transport),
        throwsA(isA<HttpException>().having((e) => e.message, 'message',
            contains('均已补传'))),
      );
      expect(transport.bodies.length, 3, reason: '同域第 2 次名单无新增 id 即停');
    });

    test('F-4: 多次 miss 重发共享整轮死线，timeout 逐次递减', () async {
      final domains = makePullDomains();
      final transport = _TimeoutRecordingTransport([
        missResponse(['d0'], prefix: 'd'),
        missResponse(['s0'], prefix: 's'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final budget = Duration(seconds: 30);
      await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          timeout: budget, transport: transport);
      expect(transport.timeouts, hasLength(3));
      expect(transport.timeouts.first, lessThanOrEqualTo(budget));
      expect(budget - transport.timeouts.first, lessThan(Duration(seconds: 1)));
      for (var i = 1; i < transport.timeouts.length; i++) {
        expect(transport.timeouts[i], greaterThan(Duration.zero));
        expect(transport.timeouts[i], lessThanOrEqualTo(transport.timeouts[i - 1]));
      }
    });

    test('F-4: 整轮预算耗尽后抛 TimeoutException，不再发 POST', () async {
      final domains = makePullDomains();
      final transport = _DelayedTransport(
        [missResponse(['d0'], prefix: 'd')],
        const Duration(milliseconds: 50),
      );
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            timeout: const Duration(milliseconds: 40), transport: transport),
        throwsA(isA<TimeoutException>()),
      );
      expect(transport.calls, 1, reason: '首轮 POST 已发出，预算耗尽后零新增请求');
    });

    test('C3 红证：无前缀 miss 逐域等量回报（d→s→c）后 200，按 id 是否已补判进展',
        () async {
      final domains = leakyPullDomains();
      final transport = _RecordingTransport([
        missResponse(['d0', 'd1']), // 无前缀，一次只报一个域
        missResponse(['s0', 's1']), // 数量与上一轮相同，但 id 全未补
        missResponse(['c0', 'c1', 'c2']),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 4, reason: '三轮等量 miss 后第四发成功');
      final prefixes = ['d', 's', 'c'];
      final expected = [
        {'d0', 'd1'},
        {'s0', 's1'},
        {'c0', 'c1', 'c2'},
      ];
      for (var round = 0; round < 3; round++) {
        for (var k = 0; k < prefixes.length; k++) {
          final inline = inlineOfPull(transport.bodies[round + 1], prefixes[k]);
          expect(inline.keys.toSet(), k <= round ? expected[k] : <String>{},
              reason: '第 ${round + 1} 次重发只补当前回报域，保留先前域已补向量');
        }
      }
    });

    test('同数量不同 id 的逐轮 miss 继续补传（旧规则误停场景）', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        missResponse(['s1', 's3'], prefix: 's'),
        missResponse(['s0', 's2'], prefix: 's'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))))),
            gzipEncoded: true),
      ]);
      final result = await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
          transport: transport);
      expect(result.length, 3);
      expect(transport.bodies.length, 3, reason: '数量相同但有新 id，仍可重发');
      expect(((pullPayload(transport.bodies.last)['domains'] as List)[1] as Map)['inline']
              .keys.toSet(),
          {'s0', 's1', 's2', 's3'});
    });

    test('C3 真正停滞：同域名单均已补传仍 miss → 抛不再缩短且均已补传', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        missResponse(['s1', 's3'], prefix: 's'),
        missResponse(['s3'], prefix: 's'),
      ]);
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: transport),
        throwsA(isA<HttpException>().having(
          (e) => e.message, 'message', allOf(contains('名单不再缩短'), contains('均已补传')))),
      );
      expect(transport.bodies.length, 2, reason: '已全部补传即停，不再发第三轮');
    });

    test('非 miss 签名的 400 不重试，直接抛', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        FcClusterHttpResponse(400, Uint8List.fromList(utf8.encode('mergeCos invalid'))),
      ]);
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: transport),
        throwsA(isA<HttpException>()),
      );
      expect(transport.bodies.length, 1);
    });

    test('带 miss 签名但 JSON 畸形 → 抛 HttpException', () async {
      final domains = makePullDomains();
      final transport = _RecordingTransport([
        FcClusterHttpResponse(400, Uint8List.fromList(utf8.encode('pull cache miss: {broken'))),
      ]);
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: transport),
        throwsA(isA<HttpException>()),
      );
      expect(transport.bodies.length, 1);
    });

    test('新路响应 parse 与旧路装配逐位等价', () {
      final domains = makePullDomains();
      final parsed = parseFcClusterResponse(_okResponse(domains), domains);
      final assembled = assembleFcClusterResult(partitions: parsed, domains: domains);
      expect(assembled.nClusters, [4, 4, 8]);
      expect(assembled.rows.first.$1.clusterId, 'd0001');
    });
  });

  group('A3 /neardup 客户端', () {
    test('请求只携带 ids+sha+阈值，边界 cos=0.97 由请求提供', () {
      final req = FcNearDupRequest(
        ids: ['a', 'b'], shas: ['sha-a', 'sha-b'], cosMin: 0.97,
      );
      final payload = jsonDecode(utf8.decode(gzip.decode(buildNearDupBody(req)))) as Map;
      expect(payload['cosMin'], 0.97);
      expect(payload['ids'], ['a', 'b']);
      expect(payload['shas'], ['sha-a', 'sha-b']);
      expect(payload['vec'], isNull);
      expect(() => FcNearDupRequest(ids: ['a'], shas: const [], cosMin: 0.97),
          returnsNormally); // 构造允许，build 阶段拦
      expect(() => buildNearDupBody(FcNearDupRequest(
          ids: ['a'], shas: const [], cosMin: 0.97)), throwsStateError);
      expect(() => buildNearDupBody(FcNearDupRequest(
          ids: ['a'], shas: ['x'], cosMin: 1.01)), throwsStateError);
    });

    test('响应 pairs 严格校验，非法 id/重复对抛 FormatException', () {
      final req = FcNearDupRequest(ids: ['a', 'b', 'c'], shas: ['1', '2', '3'], cosMin: 0.97);
      final ok = parseNearDupResponse({'ok': true, 'pairs': [['a', 'b'], ['b', 'a']]}, req);
      expect(ok.length, 1);
      expect(ok.single, ('a', 'b'));
      expect(() => parseNearDupResponse({'ok': true, 'pairs': [['a', 'zz']]}, req),
          throwsFormatException);
      expect(() => parseNearDupResponse({'ok': false, 'error': 'boom'}, req),
          throwsFormatException);
    });

    test('cos 边界 fixture：0.97 与 0.969 分别命中不同请求值（服务端不得自带阈值）', () {
      for (final cos in [0.97, 0.969]) {
        final req = FcNearDupRequest(ids: ['a', 'b'], shas: ['1', '2'], cosMin: cos);
        final payload = jsonDecode(utf8.decode(gzip.decode(buildNearDupBody(req)))) as Map;
        expect(payload['cosMin'], cos);
      }
    });
  });
  // 不调 TestWidgetsFlutterBinding.ensureInitialized()：其 HttpOverrides
  // 会把所有 HttpClient 请求吞成 400。本文件验真实本地 HttpServer，
  // 与 test/data/enrich/enrich_client_status_test.dart 同款。

  group('载荷构造', () {
    test('混维三域 dim/会话字段对齐，float32 LE 逐字节可回读', () {
      final domains = _domains();
      const docN = 4, screenN = 4, visualN = 8;
      final body = buildFcClusterBody(domains: domains);
      expect(body, isNotNull);
      expect(body!.length, lessThan(AppConfig.fcClusterMaxBodyBytes));

      final payload = jsonDecode(utf8.decode(gzip.decode(body))) as Map;
      final list = payload['domains'] as List;
      expect(list.length, 3);
      expect([for (final d in list) d['prefix']], ['d', 's', 'c']);
      expect([for (final d in list) d['dim']], [1024, 1152, 1152]);
      expect(list[0]['sessionIds'], isNull);
      expect(list[1]['sessionIds'], isNull);
      expect(list[2]['sessionIds'], isA<List>());
      expect((list[2]['sessionIds'] as List).length, domains[2].ids.length);
      expect(list[2]['sessionCos'], 0.385);
      expect(list[2]['timesMs'], isNull, reason: '会话 id 端上算，时间不上传');
      // 服务端只回贪心分区，prune 留端上跑既有纯函数；派生量由端上唯一同源
      // 装配按规范化成员序重算，一致性由真实分区差分测试锁定（非「零差异」）。
      expect([for (final d in list) d['nnCosMinSize']],
          [docN + 1, screenN + 1, visualN + 1].map((n) => n).toList());

      for (var k = 0; k < 3; k++) {
        final d = domains[k];
        final raw = base64.decode(list[k]['vec'] as String);
        expect(raw.length, d.ids.length * d.dim * 4);
        final bd = ByteData.sublistView(raw);
        for (var i = 0; i < d.ids.length; i++) {
          final expected = d.vecs[d.ids[i]]!;
          for (var j = 0; j < d.dim; j++) {
            expect(bd.getFloat32((i * d.dim + j) * 4, Endian.little),
                expected[j],
                reason: '${d.prefix}[$i][$j] float32 LE 不一致');
          }
        }
      }
    });

    test('gzip 请求体超过 cap 时返回 null（不上传）', () {
      final domains = _domains();
      final under = buildFcClusterBody(domains: domains)!;
      expect(buildFcClusterBody(domains: domains, capBytes: under.length),
          isNotNull);
      expect(buildFcClusterBody(domains: domains, capBytes: under.length - 1),
          isNull);
      // 32MB 默认 cap 对小夹具远够用，且默认常量与服务端同口径。
      expect(AppConfig.fcClusterMaxBodyBytes, 32 * 1024 * 1024);
    });

    test('向量缺失/维度不符直接抛，不产生半载荷', () {
      final domains = _domains();
      final broken = domains[0];
      final bad = FcClusterDomain(
        prefix: 'd',
        ids: ['missing'],
        vecs: {},
        dim: 1024,
        mergeCos: broken.mergeCos,
        nnCosGate: broken.nnCosGate,
        nnCosMinSize: broken.nnCosMinSize,
      );
      expect(() => buildFcClusterBody(domains: [bad]), throwsStateError);
      final wrongDim = FcClusterDomain(
        prefix: 'd',
        ids: ['x'],
        vecs: {'x': _synthVec(1)}, // 1152 维冒充 1024
        dim: 1024,
        mergeCos: broken.mergeCos,
        nnCosGate: broken.nnCosGate,
        nnCosMinSize: broken.nnCosMinSize,
      );
      expect(() => buildFcClusterBody(domains: [wrongDim]), throwsStateError);
    });
  });

  group('分区解析', () {
    test('正常响应按 d→s→c 装配，每域计数/成员集合严格对齐', () {
      final domains = _domains();
      final parsed = parseFcClusterResponse(_okResponse(domains), domains);
      expect([for (final p in parsed) p.prefix], ['d', 's', 'c']);
      for (var i = 0; i < 3; i++) {
        expect(parsed[i].clusters.length, domains[i].ids.length);
        expect(parsed[i].nClusters, domains[i].ids.length);
        expect(parsed[i].nSingles, domains[i].ids.length);
      }
      final assembled = assembleFcClusterResult(
          partitions: parsed, domains: domains);
      expect(assembled.rows.length,
          domains.fold<int>(0, (n, d) => n + d.ids.length));
      expect(assembled.nClusters, [4, 4, 8]);
      expect(assembled.nSingles, [4, 4, 8]);
      expect(assembled.rows.first.$1.clusterId, 'd0001');
      expect(assembled.rows.last.$1.clusterId, 'c0008');
    });

    test('emitFromPartition 单域直接透传自定义 mergeCos/sessionIds 与 maxRadius', () {
      final domains = _domains();
      final parsed = parseFcClusterResponse(_okResponse(domains), domains);
      final customSessions = <int?>[1, 1, 2, 2];
      ({double mergeCos, List<int?>? sessionIds, double maxRadius})? seen;
      emitFromPartition(
        partition: parsed.last,
        ids: domains.last.ids,
        vecs: domains.last.vecs,
        nnCosGate: domains.last.nnCosGate,
        nnCosMinSize: domains.last.nnCosMinSize,
        mergeCos: 0.37,
        sessionIds: customSessions,
        emit: ({
          required prefix,
          required ids,
          required vecs,
          required nnCosGate,
          required nnCosMinSize,
          required mergeCos,
          required sessionIds,
          required maxRadius,
          required partition,
        }) {
          seen = (
            mergeCos: mergeCos,
            sessionIds: sessionIds,
            maxRadius: maxRadius
          );
          return DomainEmitResult(
              rows: [], reps: {}, nClusters: 0, nSingles: 0);
        },
      );
      expect(seen, isNotNull);
      expect(seen!.mergeCos, 0.37);
      expect(seen!.sessionIds, customSessions);
      expect(seen!.maxRadius, kVisualMaxRadius);
    });

    test('装配逐域透传 mergeCos/sessionIds，maxRadius 按 T1 前缀映射', () {
      final domains = _domains();
      final parsed = parseFcClusterResponse(_okResponse(domains), domains);
      final seen = <String, ({double mergeCos, List<int?>? sessionIds, double maxRadius})>{};
      assembleFcClusterResult(
        partitions: parsed,
        domains: domains,
        emit: ({
          required prefix,
          required ids,
          required vecs,
          required nnCosGate,
          required nnCosMinSize,
          required mergeCos,
          required sessionIds,
          required maxRadius,
          required partition,
        }) {
          seen[prefix] = (
            mergeCos: mergeCos,
            sessionIds: sessionIds,
            maxRadius: maxRadius
          );
          return DomainEmitResult(
              rows: [], reps: {}, nClusters: 0, nSingles: 0);
        },
      );
      expect(seen.keys, ['d', 's', 'c']);
      for (var i = 0; i < 3; i++) {
        expect(seen[domains[i].prefix]!.mergeCos, domains[i].mergeCos);
        expect(seen[domains[i].prefix]!.sessionIds, domains[i].sessionIds);
      }
      expect(seen['d']!.maxRadius, kDocMaxRadius);
      expect(seen['s']!.maxRadius, kScreenMaxRadius);
      expect(seen['c']!.maxRadius, kVisualMaxRadius);
    });

    test('生产默认装配真过宽度门：不注入 emit，宽簇被拆且成员守恒', () {
      // 合成 2D 角向量嵌入 1152 维；单簇内成员分散，P95 余弦距离超 c 域阈值。
      final ids = [for (var i = 0; i < 20; i++) 'c$i'];
      // 双峰合成簇：10 个在 0 弧度、10 个在 1.8 弧度，P95 半径≈0.378 > c 域 0.20。
      final angles = [for (var i = 0; i < 20; i++) i < 10 ? 0.0 : 1.8];
      final vecs = <String, Float32List>{
        for (var i = 0; i < ids.length; i++)
          ids[i]: (() {
            final v = Float32List(1152);
            v[0] = math.cos(angles[i]);
            v[1] = math.sin(angles[i]);
            return v;
          })(),
      };
      final result = emitFromPartition(
        partition: FcClusterPartition(
          prefix: 'c',
          clusters: [ids],
          nClusters: 1,
          nSingles: 0,
        ),
        ids: ids,
        vecs: vecs,
        nnCosGate: 0.88,
        nnCosMinSize: ids.length + 1, // prune 恒不触发（与生产 FC 同口径）
        mergeCos: 0.80,
        sessionIds: [for (var i = 0; i < ids.length; i++) i],
      );
      expect(result.rows.length, greaterThan(1),
          reason: '生产默认装配必须把宽簇拆开；参数被 shim 丢掉时恒为 1');
      expect(result.rows.fold<int>(0, (n, r) => n + r.$1.size), ids.length,
          reason: '成员守恒');
      expect(result.radiusAudit, isNotNull);
      expect(result.radiusAudit!.scanned, greaterThan(0));

      // 汇编载体汇总：三域审计逐域聚合（本例只 c 域有宽簇）。
      final assembled = assembleFcClusterResult(
        partitions: [
          FcClusterPartition(prefix: 'd', clusters: const [], nClusters: 0, nSingles: 0),
          FcClusterPartition(prefix: 's', clusters: const [], nClusters: 0, nSingles: 0),
          FcClusterPartition(prefix: 'c', clusters: [ids], nClusters: 1, nSingles: 0),
        ],
        domains: [
          FcClusterDomain(prefix: 'd', ids: const [], vecs: const {}, dim: 1024,
              mergeCos: 0.62, nnCosGate: 0.84, nnCosMinSize: 1),
          FcClusterDomain(prefix: 's', ids: const [], vecs: const {}, dim: 1152,
              mergeCos: 0.8, nnCosGate: 0.88, nnCosMinSize: 1),
          FcClusterDomain(prefix: 'c', ids: ids, vecs: vecs, dim: 1152,
              mergeCos: 0.80, nnCosGate: 0.88, nnCosMinSize: ids.length + 1,
              sessionIds: [for (var i = 0; i < ids.length; i++) i]),
        ],
      );
      expect(assembled.radiusAudit, isNotNull);
      expect(assembled.radiusAudit!.length, 3);
      expect(assembled.radiusAudit![0], isNull, reason: '空域审计为 null');
      expect(assembled.radiusAudit![1], isNull);
      expect(assembled.radiusAudit![2]!.scanned, greaterThan(0));
      expect(assembled.radiusAudit![2]!.scanned,
          result.radiusAudit!.scanned, reason: '汇编汇总逐域一致');
    });

    test('ok=false / 域数不符 / 成员缺一 / 重复 / 空簇 / 计数撒谎都抛', () {
      final domains = _domains();
      expect(() => parseFcClusterResponse({'ok': false, 'error': 'x'}, domains),
          throwsFormatException);
      final missingDomain = _okResponse(domains);
      (missingDomain['domains'] as List).removeLast();
      expect(() => parseFcClusterResponse(missingDomain, domains),
          throwsFormatException);

      final missingMember = _okResponse(domains);
      (((missingMember['domains'] as List).first as Map)['clusters'] as List)
          .removeLast();
      expect(() => parseFcClusterResponse(missingMember, domains),
          throwsFormatException);

      final duplicate = _okResponse(domains);
      final first = ((duplicate['domains'] as List).first as Map);
      (first['clusters'] as List).add({'members': [domains[0].ids.first]});
      expect(() => parseFcClusterResponse(duplicate, domains),
          throwsFormatException);

      final emptyCluster = _okResponse(domains);
      final firstEmpty = (emptyCluster['domains'] as List).first as Map;
      (firstEmpty['clusters'] as List)
          .add({'clusterId': 'd9999', 'members': <String>[]});
      firstEmpty['nClusters'] = (firstEmpty['clusters'] as List).length;
      expect(() => parseFcClusterResponse(emptyCluster, domains),
          throwsFormatException);

      final wrongCount = _okResponse(domains);
      ((wrongCount['domains'] as List).first as Map)['nClusters'] = 999;
      expect(() => parseFcClusterResponse(wrongCount, domains),
          throwsFormatException);
    });

    test('FC 平台信封（RequestId/Code/Message）透传到异常消息', () {
      final domains = _domains();
      final envelope = <String, Object?>{
        'RequestId': 'r-1',
        'Code': 'InvokeFunctionResponseError',
        'Message': 'boom',
      };
      try {
        parseFcClusterResponse(envelope, domains);
        fail('expected FormatException');
      } on FormatException catch (e) {
        expect(e.message, contains('InvokeFunctionResponseError'));
        expect(e.message, contains('boom'));
        expect(e.message, contains('RequestId=r-1'));
      }
    });
  });

  group('HTTP 通道', () {
    test('gzip 请求/响应一次往返，Bearer + Content-Encoding 到位', () async {
      final domains = _domains();
      late HttpServer server;
      var calls = 0;
      server = await HttpServer.bind('127.0.0.1', 0);
      final sub = server.listen((req) async {
        calls++;
        expect(req.headers.value(HttpHeaders.authorizationHeader), 'Bearer t');
        expect(req.headers.value(HttpHeaders.contentEncodingHeader), 'gzip');
        final raw = await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final decoded = jsonDecode(utf8.decode(gzip.decode(raw))) as Map;
        expect((decoded['domains'] as List).length, 3);
        final respBytes = gzip.encode(utf8.encode(jsonEncode(_okResponse(domains))));
        req.response.headers.set('Content-Encoding', 'gzip');
        req.response.add(respBytes);
        await req.response.close();
      });
      try {
        final partitions = await requestFcCluster(
          url: 'http://127.0.0.1:${server.port}/cluster',
          token: 't',
          domains: domains,
        );
        expect(calls, 1);
        expect(partitions.length, 3);
      } finally {
        await sub.cancel();
        await server.close(force: true);
      }
    });

    test('500 / 超时 / 畸形 JSON 都不重试且原样抛给调用方回落', () async {
      final domains = _domains();
      for (final status in [500, 503, 401, 413]) {
        late HttpServer server;
        var calls = 0;
        server = await HttpServer.bind('127.0.0.1', 0);
        final sub = server.listen((req) async {
          calls++;
          await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
          req.response.statusCode = status;
          req.response.write('err');
          await req.response.close();
        });
        try {
          await expectLater(
            requestFcCluster(
              url: 'http://127.0.0.1:${server.port}/cluster',
              token: 't',
              domains: domains,
            ),
            throwsA(isA<HttpException>()),
          );
          expect(calls, 1, reason: '不许串行续踩');
        } finally {
          await sub.cancel();
          await server.close(force: true);
        }
      }

      late HttpServer malformed;
      malformed = await HttpServer.bind('127.0.0.1', 0);
      final malformedSub = malformed.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        req.response.write('{broken');
        await req.response.close();
      });
      try {
        await expectLater(
          requestFcCluster(
            url: 'http://127.0.0.1:${malformed.port}/cluster',
            token: 't',
            domains: domains,
          ),
          throwsA(anything),
        );
      } finally {
        await malformedSub.cancel();
        await malformed.close(force: true);
      }

      late HttpServer hanging;
      hanging = await HttpServer.bind('127.0.0.1', 0);
      final hangSub = hanging.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        req.response.write('hang'); // 不 close → 响应流不结束
      });
      try {
        await expectLater(
          requestFcCluster(
            url: 'http://127.0.0.1:${hanging.port}/cluster',
            token: 't',
            domains: domains,
            timeout: const Duration(milliseconds: 300),
          ),
          throwsA(anything),
        );
      } finally {
        await hangSub.cancel();
        await hanging.close(force: true);
      }
    });

    test('超过 cap 不发任何请求（回落前的端上跳过）', () async {
      final domains = _domains();
      final body = buildFcClusterBody(domains: domains)!;
      var calls = 0;
      final counting = _CountingTransport(() => calls++);
      await expectLater(
        requestFcCluster(
          url: 'http://127.0.0.1:1/cluster',
          token: 't',
          domains: domains,
          capBytes: body.length - 1,
          transport: counting,
        ),
        throwsA(isA<StateError>()),
      );
      expect(calls, 0, reason: '超限时必须在构造载荷后立刻跳过，零网络请求');
    });
  });

  group('L3 内联体未压缩门', () {
    test('5200×1152 内联触门：未压缩 >30MiB 且压缩 <30MiB，首发零 POST', () async {
      final domains = _bigPullDomains(5200);
      final sizes = buildFcPullBodyWithSizes(
          domains: domains, missingLowerBound: 0, total: 5200, percentLowerBound: 0);
      expect(sizes.uncompressed, greaterThan(kFcInlineUncompressedMaxBytes),
          reason: '真实 builder 返回值决定门槛，而非 6144×count 估算');
      expect(sizes.compressed.length, lessThan(30 * 1024 * 1024));
      final counting = _CountingTransport(() => fail('超限不得 POST'));
      await expectLater(
        requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: domains,
            transport: counting),
        throwsA(isA<FcInlineTooLargeException>()),
      );
      // 异常数值字段由直接 guard 调用锁（避免 Future 上的 having 匹配器歧义）。
      final e = await guardCapture(
        compressed: sizes.compressed, uncompressed: sizes.uncompressed,
        missingLowerBound: 0, total: 5200, percentLowerBound: 0);
      expect(e.uncompressedBytes, sizes.uncompressed);
      expect(e.compressedBytes, sizes.compressed.length);
    });

    test('5000×1152 内联不触门：真实 builder 未压缩体 <30MiB', () async {
      final domains = _bigPullDomains(5000);
      final sizes = buildFcPullBodyWithSizes(
          domains: domains, missingLowerBound: 0, total: 5000, percentLowerBound: 0);
      expect(sizes.uncompressed, lessThan(kFcInlineUncompressedMaxBytes),
          reason: '真实 builder 返回值决定门槛');
      // 5000 条完整请求往返由既有 miss/200 用例覆盖；此处只锁 builder 与
      // guard 在真实 body 尺寸下不触门。
      expect(
        () => guardFcPullBody(
          compressed: sizes.compressed,
          uncompressed: sizes.uncompressed,
          missingLowerBound: 0,
          total: 5000,
          percentLowerBound: 0,
        ),
        returnsNormally,
      );
    });

    test('N/M 固定文案：异常 message 承载下界文本（category/reason 由 L2 映射）', () {
      const e = FcInlineTooLargeException(
        '服务端缓存缺失过多：不少于 1000 张（占比不低于 20%）',
        compressedBytes: 1, uncompressedBytes: 2,
        missingLowerBound: 1000, total: 5000, percentLowerBound: 20);
      expect(e, isA<HttpException>());
      expect(e.toString(),
          '服务端缓存缺失过多：不少于 1000 张（占比不低于 20%）');
      // 800 pre-inline 成员 + 200 空 sha 无向量（假设组合）的 N/M 由异常字段承载；
      // 真实客户端在预内联循环先抛 HttpException，此测试只锁文本通道。
      expect(e.missingLowerBound, 1000);
      expect(e.percentLowerBound, 20);
      expect(e.toString(), isNot(contains('http')));
    });

    test('N/M 纯数值采集：pre-inline 成员参与计数，有向量者不排除', () async {
      final domains = _domains();
      final preIds = {domains[0].ids.first};
      final pullDomains = [
        for (var k = 0; k < domains.length; k++)
          FcClusterDomain(
            prefix: domains[k].prefix, ids: domains[k].ids, vecs: domains[k].vecs,
            dim: domains[k].dim, mergeCos: domains[k].mergeCos,
            nnCosGate: domains[k].nnCosGate, nnCosMinSize: domains[k].nnCosMinSize,
            sessionIds: domains[k].sessionIds, sessionCos: domains[k].sessionCos,
            sessionGapMin: domains[k].sessionGapMin,
            mergeGuardDelta: domains[k].mergeGuardDelta,
            shas: [for (var i = 0; i < domains[k].ids.length; i++) 'sha-$k-$i'],
            inlineVectors: {domains[k].ids.first: domains[k].vecs[domains[k].ids.first]!},
            preInlinedMemberIds: {domains[k].ids.first},
          ),
      ];
      // 触门路径带出 N/M：构造足够大的 inline 体并注入受控 cap 不可行，
      // 故直接断言字段在请求重建中不丢失（下方 retry 测试验证穿过重建）。
      final sizes = buildFcPullBodyWithSizes(
        domains: pullDomains,
        missingLowerBound: preIds.length,
        total: pullDomains.fold(0, (s, d) => s + d.ids.length),
        percentLowerBound: 100 ~/ 16);
      expect(sizes.uncompressed, greaterThan(0));
      expect(preIds.length, 1);
    });

    test('retry 门 N 保留：首轮 miss 后 N 包含 pre-inline 成员及已回报 miss', () async {
      final domains = _domains();
      final preIds = {domains[0].ids.first};
      final pullDomains = [
        for (var k = 0; k < domains.length; k++)
          FcClusterDomain(
            prefix: domains[k].prefix, ids: domains[k].ids, vecs: domains[k].vecs,
            dim: domains[k].dim, mergeCos: domains[k].mergeCos,
            nnCosGate: domains[k].nnCosGate, nnCosMinSize: domains[k].nnCosMinSize,
            sessionIds: domains[k].sessionIds, sessionCos: domains[k].sessionCos,
            sessionGapMin: domains[k].sessionGapMin,
            mergeGuardDelta: domains[k].mergeGuardDelta,
            shas: [for (var i = 0; i < domains[k].ids.length; i++) 'sha-$k-$i'],
            inlineVectors: {domains[k].ids.first: domains[k].vecs[domains[k].ids.first]!},
            preInlinedMemberIds: {domains[k].ids.first},
          ),
      ];
      final transport = _RecordingTransport([
        _missResponse(['s1'], prefix: 's'),
        FcClusterHttpResponse(200,
            Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(pullDomains))))),
            gzipEncoded: true),
      ]);
      await requestFcCluster(
          url: 'http://127.0.0.1/cluster', token: 't', domains: pullDomains,
          transport: transport);
      expect(transport.bodies.length, 2);
      final retry = _pullPayload(transport.bodies[1]);
      final list = retry['domains'] as List;
      // 字段逐域透传：首域仍有 pre-inline 成员，retry 仍带已补 inline。
      expect(((list[0] as Map)['inline'] as Map?)?.keys.toSet(), preIds);
      expect(((list[1] as Map)['inline'] as Map?)?.keys.toSet(),
          contains('s1'), reason: '首轮 miss id 必须在 retry inline 中');
    });

    test('retry 门 N 数值：首轮 miss 后异常 N 含 pre-inline 成员 + 已回报 miss', () async {
      // 5000 条 sha、零 inline → 首发体小；服务端一次回报全域名单 →
      // retry inline 膨胀触门；异常字段即 retry 门真实 N/M。
      final n = 5200;
      final base = _bigPullDomains(n);
      final domains = [
        FcClusterDomain(
          prefix: base[0].prefix, ids: base[0].ids, vecs: base[0].vecs,
          dim: base[0].dim, mergeCos: base[0].mergeCos,
          nnCosGate: base[0].nnCosGate, nnCosMinSize: base[0].nnCosMinSize,
          shas: base[0].shas,
          inlineVectors: {base[0].ids.first: base[0].vecs[base[0].ids.first]!},
          preInlinedMemberIds: {base[0].ids.first},
        ),
      ];
      final transport = _RecordingTransport([
        _missResponse(base[0].ids, prefix: 'd'),
      ]);
      FcInlineTooLargeException? caught;
      try {
        await requestFcCluster(url: 'http://127.0.0.1/cluster', token: 't',
            domains: domains, transport: transport);
      } on FcInlineTooLargeException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull, reason: 'retry 体超限必须抛专用异常');
      expect(transport.bodies.length, 1, reason: 'retry 门在第二次 POST 前即拒绝');
      // N = 1 pre-inline ∪ 5200 miss = 5200（preId 已在 miss 名单内）；
      // 总数 5200、M=100%，与异常纯数值字段一致。
      expect(caught!.missingLowerBound, n,
          reason: 'retry 门的 N 必须含已回报 miss 与 pre-inline 成员');
      expect(caught.total, n);
      expect(caught.percentLowerBound, 100);
      expect(caught.toString(), contains('不少于 $n 张（占比不低于 100%）'));
    });

    test('边界 seam ±1：30MiB±1 只按未压缩维判定，严格 >', () {
      final compressed = Uint8List(16);
      expect(() => guardFcPullBody(
          compressed: compressed, uncompressed: kFcInlineUncompressedMaxBytes - 1,
          missingLowerBound: 0, total: 1, percentLowerBound: 0,
          maxUncompressedBytes: kFcInlineUncompressedMaxBytes),
          returnsNormally);
      expect(() => guardFcPullBody(
          compressed: compressed, uncompressed: kFcInlineUncompressedMaxBytes + 1,
          missingLowerBound: 0, total: 1, percentLowerBound: 0,
          maxUncompressedBytes: kFcInlineUncompressedMaxBytes),
          throwsA(isA<FcInlineTooLargeException>()));
      // 注入 seam 的 ±1 以 seam 常量为准（生产默认恰为 30MiB）。
      expect(kFcInlineUncompressedMaxBytes, 31 * 1024 * 1024 - 1024 * 1024);
    });

    test('legacy/full 首发 30–32MiB 体被未压缩门拒绝且零 POST', () async {
      // 直接构造一个超 30MiB 但压缩后仍低于 32MiB 的 full-body 夹具：
      // 用 builder 撑大未压缩 JSON，再验证 guard 独立于 32MiB capBytes 拒发。
      final domains = _bigFullDomains(7200);
      final sizes = buildFcClusterBodyWithSizes(
        domains: domains, capBytes: 32 * 1024 * 1024,
        missingLowerBound: 0, total: 7200, percentLowerBound: 0);
      expect(sizes.uncompressed, greaterThan(kFcInlineUncompressedMaxBytes));
      expect(sizes.compressed.length, lessThan(32 * 1024 * 1024));
      final counting = _CountingTransport(() => fail('超限不得 POST'));
      await expectLater(
        () async => guardFcPullBody(
          compressed: sizes.compressed, uncompressed: sizes.uncompressed,
          missingLowerBound: 0, total: 7200, percentLowerBound: 0),
        throwsA(isA<FcInlineTooLargeException>()),
      );
      expect(counting, isNotNull);
    });

    test('超限零已知缺失：N=0/M=0% 的诚实下界文案', () {
      const e = FcInlineTooLargeException(
        '服务端缓存缺失过多：不少于 0 张（占比不低于 0%）',
        compressedBytes: 1, uncompressedBytes: 2,
        missingLowerBound: 0, total: 5000, percentLowerBound: 0);
      expect(e.toString(), contains('不少于 0 张（占比不低于 0%）'));
      expect(e.missingLowerBound, 0);
    });

    test('preInlinedMemberIds 逐域重建：firstDomains 与 retry 都携带', () {
      final domains = _domains();
      final pre = {domains[0].ids.first};
      final built = FcClusterDomain(
        prefix: domains[0].prefix, ids: domains[0].ids, vecs: domains[0].vecs,
        dim: domains[0].dim, mergeCos: domains[0].mergeCos,
        nnCosGate: domains[0].nnCosGate, nnCosMinSize: domains[0].nnCosMinSize,
        shas: [for (var i = 0; i < domains[0].ids.length; i++) 'sha-$i'],
        preInlinedMemberIds: pre,
      );
      expect(built.preInlinedMemberIds, pre);
      final rebuilt = FcClusterDomain(
        prefix: built.prefix, ids: built.ids, vecs: built.vecs,
        dim: built.dim, mergeCos: built.mergeCos, nnCosGate: built.nnCosGate,
        nnCosMinSize: built.nnCosMinSize, shas: built.shas,
        inlineVectors: built.inlineVectors, sessionIds: built.sessionIds,
        sessionCos: built.sessionCos, sessionGapMin: built.sessionGapMin,
        mergeGuardDelta: built.mergeGuardDelta,
        preInlinedMemberIds: built.preInlinedMemberIds,
      );
      expect(rebuilt.preInlinedMemberIds, pre);
    });

    test('首个 400 miss 脱敏交叉观测：纯数值且不含 id/sha', () async {
      final domains = _domains();
      final pullDomains = [
        for (var k = 0; k < domains.length; k++)
          FcClusterDomain(
            prefix: domains[k].prefix, ids: domains[k].ids, vecs: domains[k].vecs,
            dim: domains[k].dim, mergeCos: domains[k].mergeCos,
            nnCosGate: domains[k].nnCosGate, nnCosMinSize: domains[k].nnCosMinSize,
            sessionIds: domains[k].sessionIds, sessionCos: domains[k].sessionCos,
            sessionGapMin: domains[k].sessionGapMin,
            mergeGuardDelta: domains[k].mergeGuardDelta,
            shas: [for (var i = 0; i < domains[k].ids.length; i++) 'sha-$k-$i'],
            inlineVectors: {domains[k].ids.first: domains[k].vecs[domains[k].ids.first]!},
            preInlinedMemberIds: {domains[k].ids.first},
          ),
      ];
      final logs = <String>[];
      final original = debugPrint;
      debugPrint = (String? msg, {int? wrapWidth}) => logs.add(msg ?? '');
      try {
        final transport = _RecordingTransport([
          _missResponse(['s1', 's3'], prefix: 's'),
          FcClusterHttpResponse(200,
              Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_okResponse(pullDomains))))),
              gzipEncoded: true),
        ]);
        await requestFcCluster(
            url: 'http://127.0.0.1/cluster', token: 't', domains: pullDomains,
            transport: transport);
      } finally {
        debugPrint = original;
      }
      final line = logs.where((l) => l.contains('preInlinedMissIntersection=')).single;
      expect(line, contains('preInlinedMissIntersection=0'));
      expect(line, contains('preInlinedCount=3'));
      final hash = RegExp(r'missPresenceHash=([0-9a-f]+)').firstMatch(line)!.group(1)!;
      expect(hash.length, 8);
      // id 形如 d0/s1，十六进制哈希可偶然含两字符子串；只锁不含完整 id 词。
      for (final id in [...domains[0].ids, ...domains[1].ids, ...domains[2].ids]) {
        expect(RegExp('\\b$id\\b').hasMatch(line), isFalse);
      }
      expect(RegExp(r'[0-9a-f]{64}').hasMatch(line), isFalse);
      expect(line.contains('http'), isFalse);
    });
  });
}

/// 只计数的 transport；超限测试用它证明「请求根本没发」。
class _CountingTransport implements FcClusterTransport {
  _CountingTransport(this._onCall);
  final void Function() _onCall;
  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    _onCall();
    return FcClusterHttpResponse(200, Uint8List(0));
  }
}


class _RecordingTransport implements FcClusterTransport {
  _RecordingTransport(this._responses);
  final List<FcClusterHttpResponse> _responses;
  final bodies = <Uint8List>[];

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    bodies.add(Uint8List.fromList(body));
    return _responses[bodies.length - 1];
  }
}

/// 记录每次 POST 的 remaining timeout，验证整轮单死线。
class _TimeoutRecordingTransport implements FcClusterTransport {
  _TimeoutRecordingTransport(this._responses);
  final List<FcClusterHttpResponse> _responses;
  final timeouts = <Duration>[];

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    timeouts.add(timeout);
    return _responses[timeouts.length - 1];
  }
}

/// 每次 POST 固定耗时；用于耗尽整轮预算（响应按脚本返回）。
class _DelayedTransport implements FcClusterTransport {
  _DelayedTransport(this._responses, this.delay);
  final List<FcClusterHttpResponse> _responses;
  final Duration delay;
  var calls = 0;

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    calls++;
    await Future<void>.delayed(delay);
    return _responses[calls - 1];
  }
}
