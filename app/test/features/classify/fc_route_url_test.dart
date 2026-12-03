/// C1 端点归一：裸域名 / 完整 /cluster、/neardup 两路由共用同一配置值（零网络）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/fc_cluster_client.dart';

const _origin = 'https://h';

final class _RecordingTransport implements FcClusterTransport {
  _RecordingTransport(this._payload);
  final Map<String, Object?> _payload;
  final urls = <String>[];

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    urls.add(url);
    return FcClusterHttpResponse(
      200,
      Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(_payload)))),
      gzipEncoded: true,
    );
  }
}

final class _ClusterTransport extends _RecordingTransport {
  _ClusterTransport(List<FcClusterDomain> domains)
      : super({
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
        });
}

List<FcClusterDomain> _testDomains() => [
      FcClusterDomain(
        prefix: 'd',
        ids: const ['d0'],
        vecs: {'d0': Float32List(1)},
        dim: 1,
        mergeCos: 0.6,
        nnCosGate: 0.8,
        nnCosMinSize: 1,
      ),
    ];

void main() {
  const cases = <(String, String, String)>[
    (_origin, '$_origin/cluster', '$_origin/neardup'),
    ('$_origin/', '$_origin/cluster', '$_origin/neardup'),
    ('$_origin/cluster', '$_origin/cluster', '$_origin/neardup'),
    ('$_origin/cluster/', '$_origin/cluster', '$_origin/neardup'),
    ('$_origin/neardup', '$_origin/cluster', '$_origin/neardup'),
    ('$_origin/api/cluster', '$_origin/api/cluster', '$_origin/api/neardup'),
    (
      '$_origin/clusterism',
      '$_origin/clusterism/cluster',
      '$_origin/clusterism/neardup'
    ),
  ];

  group('fcRouteUrl helper table', () {
    for (final (base, clusterUrl, nearDupUrl) in cases) {
      test('$base → $clusterUrl / $nearDupUrl', () {
        expect(fcRouteUrl(base, 'cluster'), clusterUrl);
        expect(fcRouteUrl(base, 'neardup'), nearDupUrl);
      });
    }
  });

  group('requestFcCluster through recording transport', () {
    for (final base in [_origin, '$_origin/cluster', '$_origin/neardup']) {
      test('$base → $_origin/cluster', () async {
        final domains = _testDomains();
        final transport = _ClusterTransport(domains);
        await requestFcCluster(
          url: base,
          token: 't',
          domains: domains,
          transport: transport,
        );
        expect(transport.urls, ['$_origin/cluster']);
      });
    }
  });

}
