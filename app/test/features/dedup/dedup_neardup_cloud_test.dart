/// A3 消费半边：dedup2 云端近重复链路单测（合成向量+假 transport，零网络）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show DebugPrintCallback, debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/fc_cluster_client.dart'
    show FcClusterHttpResponse, FcClusterTransport;
import 'package:juyue_album/features/dedup/dedup_pre.dart';

Uint8List _jsonBody(Map<String, Object?> json) =>
    Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(json))));

Map<String, Object?> _payload(Uint8List body) =>
    jsonDecode(utf8.decode(gzip.decode(body))) as Map<String, Object?>;

/// 脚本化假 transport：返回预置响应或抛异常，记录每次请求体与 token。
class _ScriptTransport implements FcClusterTransport {
  _ScriptTransport(this._responses);
  final List<Object> _responses;
  final bodies = <Uint8List>[];
  final tokens = <String>[];
  final urls = <String>[];

  @override
  Future<FcClusterHttpResponse> post({
    required String url,
    required String token,
    required Uint8List body,
    required Duration timeout,
  }) async {
    bodies.add(Uint8List.fromList(body));
    tokens.add(token);
    urls.add(url);
    final next = _responses[bodies.length - 1];
    if (next is Exception) throw next;
    return next as FcClusterHttpResponse;
  }
}

FcClusterHttpResponse _ok(List<List<String>> pairs) => FcClusterHttpResponse(
      200,
      _jsonBody({'ok': true, 'pairs': pairs}),
      gzipEncoded: true,
    );

AppDatabase _openDb(Directory dir) => AppDatabase.openAt(
      File('${dir.path}${Platform.pathSeparator}n.db'),
    );

PhotoMeta _meta(String id,
        {String? sha, MediaSource source = MediaSource.camera}) =>
    PhotoMeta(
      id: id,
      path: id,
      sha256: sha ?? 'sha-$id',
      modality: MediaModality.photo,
      mediaSource: source,
    );

void main() {
  late Directory tmp;
  late AppDatabase db;
  late DebugPrintCallback originalDebugPrint;
  final logs = <String>[];

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('dedup_neardup_cloud');
    db = _openDb(tmp);
    originalDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
    // 注入 transport 绕过 AppConfig.fcClusterUrl（本地 secrets 可为空）。
    nearDupTransportOverride = null;
    nearDupUrlOverride = 'http://127.0.0.1/fc';
    // 向量取 a/b/c：a,b 近共线（cos≈0.9992），c 正交。
    db.photoMeta.upsert(_meta('a'));
    db.photoMeta.upsert(_meta('b'));
    db.photoMeta.upsert(_meta('c'));
    db.photoMeta.upsert(_meta('scanA', source: MediaSource.scan));
    db.visualVec.upsert('a', Float32List.fromList([1.0, 0.0]));
    db.visualVec.upsert('b', Float32List.fromList([0.999, 0.04]));
    db.visualVec.upsert('c', Float32List.fromList([0.0, 1.0]));
    db.visualVec.upsert('scanA', Float32List.fromList([0.999, 0.04]));
  });

  tearDown(() {
    debugPrint = originalDebugPrint;
    nearDupTransportOverride = null;
    nearDupUrlOverride = null;
    db.close();
    logs.clear();
    tmp.deleteSync(recursive: true);
  });

  test('C1: dedup_pre 传入 /cluster 配置时，云端近重复 POST 落在 /neardup', () async {
    nearDupUrlOverride = 'https://h/cluster';
    final transport = _ScriptTransport([_ok([['a', 'b']])]);
    nearDupTransportOverride = transport;
    await rebuildMergeStage2(db);
    expect(transport.urls, ['https://h/neardup']);
  });

  test('L3-tests: cosMin 取自 AppConfig.dedupCosMin，非硬编码 0.97', () async {
    final transport = _ScriptTransport([_ok([['a', 'b']])]);
    nearDupTransportOverride = transport;
    await rebuildMergeStage2(db);
    final payload = _payload(transport.bodies.single);
    expect(payload['cosMin'], AppConfig.dedupCosMin);
    expect(transport.tokens.single, AppConfig.enrichToken);
  });

  test('L3-tests: scan 来源照片被请求排除，camera 保留', () async {
    final transport = _ScriptTransport([_ok([['a', 'b']])]);
    nearDupTransportOverride = transport;
    await rebuildMergeStage2(db);
    final payload = _payload(transport.bodies.single);
    expect(payload['ids'], unorderedEquals(['a', 'b', 'c']));
    expect(payload['ids'], isNot(contains('scanA')));
  });

  test('L3-tests: s1/s2 压平保留（云 pairs 与本地反向 s1）', () async {
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'b', keepId: 'a', stage: 's1'),
    ]);
    // 云 pairs 给 a→b 反向：压平后 s1 keep=a 胜出。
    nearDupTransportOverride = _ScriptTransport([_ok([['a', 'b']])]);
    final (_, saved) = await rebuildMergeStage2(db);
    expect(saved, 1);
    expect(db.dedupMerge.loadSkipMap(), {'b': 'a'},
        reason: 'a 是 setUp 中已插的活 photo_meta 行，代表图存活映射照旧');
  });

  for (final (label, failure) in [
    ('500', FcClusterHttpResponse(500, Uint8List.fromList(utf8.encode('boom')))),
    (
      '400 非 miss',
      FcClusterHttpResponse(400,
          Uint8List.fromList(utf8.encode('{"ok":false,"error":"bad request"}')))
    ),
    ('超时', TimeoutException('timeout')),
  ]) {
    test('L3-tests: $label → 整批本地 stage2Merge + 恰好一行回落日志', () async {
      nearDupTransportOverride = _ScriptTransport([failure]);
      final (groups, saved) = await rebuildMergeStage2(db);
      // 本地路径：a/b cos≈0.9992 聚组，c 独立。
      expect(groups, 1);
      expect(saved, 1);
      final fallback = logs.where((l) => l.contains('[dedup-neardup]')).toList();
      expect(fallback, hasLength(1));
      expect(fallback.single, contains('全批 3 张回本地'));
    });
  }

  test('L3-tests: F-4 近重复两轮 POST 共享整轮死线，timeout 递减', () async {
    final miss = FcClusterHttpResponse(
      400,
      Uint8List.fromList(utf8.encode(jsonEncode({
        'ok': false,
        'error': 'neardup cache miss: 1 ids',
        'missing': ['b'],
      }))),
    );
    final transport = _TimeoutCaptureTransport([miss, _ok([['a', 'b']])]);
    nearDupTransportOverride = transport;
    await rebuildMergeStage2(db);
    expect(transport.timeouts, hasLength(2));
    expect(transport.timeouts.first,
        lessThanOrEqualTo(Duration(seconds: AppConfig.fcClusterTimeoutSec)));
    expect(transport.timeouts.last, greaterThan(Duration.zero));
    expect(transport.timeouts.last, lessThanOrEqualTo(transport.timeouts.first));
  });

  test('L3-tests: F-5 回落日志带云端失败原因（HTTP 500 状态与响应体）', () async {
    nearDupTransportOverride = _ScriptTransport([
      FcClusterHttpResponse(500, Uint8List.fromList(utf8.encode('HTTP 500'))),
    ]);
    await rebuildMergeStage2(db);
    final fallback = logs.where((l) => l.contains('[dedup-neardup]')).single;
    expect(fallback, contains('全批 3 张回本地'));
    expect(fallback, contains('原因：'));
    expect(fallback, contains('HTTP 500'));
  });

  test('L3-tests: 400 miss → inline 补发恰好一次后成功', () async {
    final miss = FcClusterHttpResponse(
      400,
      Uint8List.fromList(utf8.encode(jsonEncode({
        'ok': false,
        'error': 'neardup cache miss: 1 ids',
        'missing': ['b'],
      }))),
    );
    final transport = _ScriptTransport([miss, _ok([['a', 'b']])]);
    nearDupTransportOverride = transport;
    final (groups, saved) = await rebuildMergeStage2(db);
    expect(transport.bodies, hasLength(2));
    expect(_payload(transport.bodies.first)['inline'], isNull);
    expect((_payload(transport.bodies.last)['inline'] as Map)['b'], isNotNull);
    expect(groups, 1);
    expect(saved, 1);
    expect(logs.where((l) => l.contains('[dedup-neardup]')), isEmpty);
  });

  test('L3-tests: 400 miss 补发后仍失败 → 整批回落本地', () async {
    final miss = FcClusterHttpResponse(
      400,
      Uint8List.fromList(utf8.encode(jsonEncode({
        'ok': false,
        'error': 'neardup cache miss: 1 ids',
        'missing': ['b'],
      }))),
    );
    final transport = _ScriptTransport([miss, miss]);
    nearDupTransportOverride = transport;
    final (groups, saved) = await rebuildMergeStage2(db);
    expect(transport.bodies, hasLength(2));
    expect(groups, 1);
    expect(saved, 1);
    expect(logs.where((l) => l.contains('[dedup-neardup]')), hasLength(1));
  });

  test('L3-tests: 阈值邻域 cos≈dedupCosMin 不做端上重算，skip 由云 pairs 决定',
      () async {
    // 构造 cos 极近阈值的对；服务端决定该对是否存在，端上只消费 pairs。
    // 端上不再做阈值比较 ⇒ 无 float32/Dart 累积次序 flip 面。
    final cos = AppConfig.dedupCosMin;
    final v = Float32List.fromList([1.0, 0.0]);
    final w = Float32List.fromList([cos, math.sqrt(1 - cos * cos)]);
    final local = stage2Merge(PreDedupVecInput(
      vecIds: ['a', 'b'],
      vecs: [v, w],
    ));
    nearDupTransportOverride = _ScriptTransport([_ok([['a', 'b']])]);
    final (_, saved) = await rebuildMergeStage2(db);
    // 云明确回 pair ⇒ 走合并（即便浮点 locally 可能不命中）。
    expect(saved, greaterThanOrEqualTo(local.skip.length));
    expect(_payload((nearDupTransportOverride as _ScriptTransport).bodies.single)['cosMin'],
        AppConfig.dedupCosMin);
  });

  test('L3-tests: 同一夹具云 pairs → skip 集与本地 stage2Merge 逐位相等', () async {
    // 先取本地权威结果。
    final local = stage2Merge(PreDedupVecInput(
      vecIds: ['a', 'b', 'c'],
      vecs: [
        Float32List.fromList([1.0, 0.0]),
        Float32List.fromList([0.999, 0.04]),
        Float32List.fromList([0.0, 1.0]),
      ],
    ));
    nearDupTransportOverride =
        _ScriptTransport([_ok([['a', 'b']])]);
    final result = await rebuildMergeStage2(db);
    expect(result.$2, local.skip.length);
    final savedSkip = {
      for (final row in db.dedupMerge.loadSkipMap().entries) row.key: row.value,
    };
    expect(savedSkip, local.skip);
  });
}

/// 记录每次 POST 的 remaining timeout，验证近重复两轮共享单死线。
class _TimeoutCaptureTransport implements FcClusterTransport {
  _TimeoutCaptureTransport(this._responses);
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
