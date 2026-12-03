/// EnrichClient 上传回归（2026-09-17 OOM 终版：中图字节直传）。
///
/// 用本地 HttpServer 收 multipart，校验：① 请求体与服务端字节级
/// multipart 解析一致（photo_id + 图片原样字节）；② Content-Length
/// 正确（pre+bytes+post）；③ 响应解析含 main_tag/visual_vec。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'dart:typed_data';

import 'package:juyue_album/data/enrich/enrich_client.dart';

/// 起本地 HttpServer 收 multipart，按服务端 app.py 同款字节级逻辑切分，
/// 回填各部件值（rawByName[name]）与出现顺序（partOrder）。harness 供下方
/// 用例复用。
class _Capture {
  String? photoId;
  List<int>? image;
  String? sha256;
  var hasShaPart = false;
  var contentLength = 0;
  var bodyLength = 0;

  /// 部件名→原始字节（用于断言「不存在」类负例）。
  final Map<String, List<int>> rawByName = {};

  /// 部件名按其在请求体中出现的先后顺序（字节级，切分自左向右）。
  final List<String> partOrder = [];

  List<dynamic> responseTags = const [
    ['cat', 0.51]
  ];

  Future<(HttpServer, StreamSubscription<HttpRequest>)> start() async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final sub = server.listen((req) async {
      contentLength = req.headers.contentLength;
      final body = await req.fold<List<int>>(
          <int>[], (acc, d) => acc..addAll(d));
      bodyLength = body.length;
      final ct = req.headers.value('content-type')!;
      final b = ct.split(';')
          .map((s) => s.trim())
          .firstWhere((s) => s.startsWith('boundary='))
          .split('=')[1];
      final delim = utf8.encode('--$b');
      final parts = _splitBytes(body, delim);
      for (final raw in parts) {
        var seg = raw;
        if (_startsWith(seg, utf8.encode('\r\n'))) {
          seg = seg.sublist(2);
        }
        if (seg.length >= 2 &&
            seg[seg.length - 2] == 13 &&
            seg[seg.length - 1] == 10) {
          seg = seg.sublist(0, seg.length - 2);
        }
        final idx = _indexOf(seg, utf8.encode('\r\n\r\n'));
        if (idx < 0) continue;
        final head = utf8.decode(seg.sublist(0, idx));
        final data = seg.sublist(idx + 4);
        if (head.contains('name="photo_id"')) {
          photoId = utf8.decode(data);
          rawByName['photo_id'] = data;
          partOrder.add('photo_id');
        } else if (head.contains('name="image"')) {
          image = data;
          rawByName['image'] = data;
          partOrder.add('image');
        } else if (head.contains('name="sha256"')) {
          sha256 = utf8.decode(data);
          hasShaPart = true;
          rawByName['sha256'] = data;
          partOrder.add('sha256');
        }
      }
      final resp = {
        'ok': true,
        'photo_id': photoId,
        'tags': responseTags,
        'top': 'cat',
        'main_tag': 4,
        'ocr': {'text': '', 'n_blocks': 0, 'mean_score': 0.0, 'density': 0.0},
        'ocr_vec': null,
        'visual_vec': List.filled(2048, 0.01),
        'partial': [],
        'elapsed_ms': 5,
      };
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(resp));
      await req.response.close();
    });
    return (server, sub);
  }
}

void main() {
  test('流式上传：服务端字节级校验 + 响应解析', () async {
    final dir = Directory.systemTemp.createTempSync('enrich_cli');
    final img = File('${dir.path}/t.jpg');
    // 伪 JPEG：含 0x00-0xFF 全字节域，验证二进制安全。
    final payload = List<int>.generate(70000, (i) => i & 0xFF);
    img.writeAsBytesSync(payload);

    final cap = _Capture();
    final (server, serve) = await cap.start();

    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    final r = await client.enrichOne(
      photoId: 'p_test_1',
      uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
      width: 100,
      height: 100,
    );

    expect(cap.photoId, 'p_test_1');
    expect(cap.image, payload); // 字节精确（含全字节域）
    expect(cap.contentLength, greaterThan(payload.length)); // CL 含 multipart 包装
    expect(r.mainTag, 4);
    expect(r.tags.single[0], 'cat');
    expect(r.visualVec!.length, 2048);
    expect(r.partial, isEmpty);

    await serve.cancel();
    await server.close();
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('#288：tags 混入标量时解析期只保留 List 项', () async {
    final dir = Directory.systemTemp.createTempSync('enrich_tags_scalar');
    final cap = _Capture()
      ..responseTags = const ['cat', 7, ['dog', 0.9], false, null];
    final (server, serve) = await cap.start();
    addTearDown(() async {
      await serve.cancel();
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    });
    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    final r = await client.enrichOne(
      photoId: 'p_tags_scalar',
      uploadBytes: Uint8List(1),
      width: 1,
      height: 1,
    );
    expect(r.tags, [['dog', 0.9]],
        reason: '非 List 标量不得进入消费端');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('传入 sha256：服务端收到 sha256 部件且值精确', () async {
    final dir = Directory.systemTemp.createTempSync('enrich_cli_sha');
    final img = File('${dir.path}/t.jpg');
    final payload = List<int>.generate(4096, (i) => i & 0xFF);
    img.writeAsBytesSync(payload);

    final cap = _Capture();
    final (server, serve) = await cap.start();

    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    const sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; // 64 位 hex 形态
    final r = await client.enrichOne(
      photoId: 'p_sha_1',
      sha256: sha,
      uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
      width: 100,
      height: 100,
    );

    expect(cap.hasShaPart, isTrue);
    expect(cap.sha256, sha); // 值精确等于传入值
    expect(cap.photoId, 'p_sha_1'); // photo_id 部件仍完整
    expect(cap.image, payload); // image 部件仍完整
    // 位置断言（字节级）：sha256 部件必须夹在 photo_id 之后、image 之前。
    expect(cap.partOrder, ['photo_id', 'sha256', 'image']);
    expect(cap.contentLength, cap.bodyLength); // CL = pre+bytes+post
    expect(cap.contentLength, greaterThan(payload.length + sha.length));
    expect(r.mainTag, 4);

    await serve.cancel();
    await server.close();
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('不传 sha256（null）：部件中不存在 name="sha256"', () async {
    final dir = Directory.systemTemp.createTempSync('enrich_cli_nosha');
    final img = File('${dir.path}/t.jpg');
    final payload = List<int>.generate(4096, (i) => i & 0xFF);
    img.writeAsBytesSync(payload);

    final cap = _Capture();
    final (server, serve) = await cap.start();

    final client = EnrichClient(
      url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
      token: 't',
    );
    await client.enrichOne(
      photoId: 'p_nosha_1',
      uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
      width: 100,
      height: 100,
    );

    expect(cap.hasShaPart, isFalse); // 字节级旧格式兼容
    expect(cap.rawByName.containsKey('sha256'), isFalse);
    expect(cap.photoId, 'p_nosha_1');
    expect(cap.image, payload);

    await serve.cancel();
    await server.close();
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('EnrichClient.close() 关闭底层 HttpClient', () {
    final client = EnrichClient();
    // HttpClient.close() 无返回值，只验证不抛异常
    expect(() => client.close(), returnsNormally);
  });

  // ── Task 3a: faces 解析 + 缩放数学 ──

  /// 构造含 faces 字段的响应 JSON（覆盖 2 脸/空/null/缺 vec 容错）
  Map<String, dynamic> faceResp({
    List<Map<String, dynamic>>? faces,
    bool omitFaces = false,
  }) {
    final base = <String, dynamic>{
      'ok': true,
      'tags': [],
      'top': null,
      'main_tag': null,
      'ocr': {'text': '', 'n_blocks': 0, 'mean_score': 0.0, 'density': 0.0},
      'ocr_vec': null,
      'visual_vec': null,
      'partial': <String>[],
    };
    if (!omitFaces) base['faces'] = faces;
    return base;
  }

  List<double> faceVec([double v = 0.01]) => List.filled(512, v);

  group('faces 解析', () {
    test('2 脸正常解析', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face2');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(faces: [
          {
            'bbox': [10.0, 20.0, 100.0, 200.0],
            'score': 0.95,
            'vec': faceVec(0.1),
            'crop': 'Y3JvcDE=',
            'eye_ratio': 0.3,
            'energy': 250000.0,
          },
          {
            'bbox': [50.0, 60.0, 300.0, 400.0],
            'score': 0.88,
            'vec': faceVec(0.2),
            'crop': 'Y3JvcDI=',
            'eye_ratio': 0.4,
            'energy': 180000.0,
          },
        ]);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_face',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.faces.length, 2);
      expect(r.faces[0].bboxMid, [10.0, 20.0, 100.0, 200.0]);
      expect(r.faces[0].score, 0.95);
      expect(r.faces[0].vec.length, 512);
      expect(r.faces[0].cropB64, 'Y3JvcDE=');
      expect(r.faces[0].eyeRatio, 0.3);
      expect(r.faces[1].bboxMid, [50.0, 60.0, 300.0, 400.0]);
      await server.close();
      dir.deleteSync(recursive: true);
    });

    test('faces 字段缺失 → 空列表', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face_omit');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(omitFaces: true);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_no_faces',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.faces, isEmpty);
      await server.close();
      dir.deleteSync(recursive: true);
    });

    test('faces: null → 空列表', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face_null');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(faces: null);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_null_faces',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.faces, isEmpty);
      await server.close();
      dir.deleteSync(recursive: true);
    });

    test('单脸缺 vec → 该脸丢弃，其余保留', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face_no_vec');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(faces: [
          {
            'bbox': [10.0, 20.0, 100.0, 200.0],
            'score': 0.9,
            // 缺 vec
            'crop': 'Y3JvcDE=',
          },
          {
            'bbox': [50.0, 60.0, 300.0, 400.0],
            'score': 0.8,
            'vec': faceVec(0.5),
            'crop': 'Y3JvcDI=',
          },
        ]);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_partial_face',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.faces.length, 1);
      expect(r.faces[0].bboxMid, [50.0, 60.0, 300.0, 400.0]);
      await server.close();
      dir.deleteSync(recursive: true);
    });

    test('单脸缺 bbox → 该脸丢弃', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face_no_bbox');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(faces: [
          {
            'score': 0.9,
            'vec': faceVec(0.1),
            // 缺 bbox
          },
        ]);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_no_bbox',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.faces, isEmpty);
      await server.close();
      dir.deleteSync(recursive: true);
    });
  });

  group('mapFacesToOriginalSpace 缩放数学', () {
    test('正方形 1280→3000：sx=sy=3000/1280', () {
      final faces = [
        EnrichFace(
          bboxMid: [100.0, 200.0, 500.0, 600.0],
          score: 0.9,
          vec: faceVec(),
          cropB64: '',
          eyeRatio: 0.3,
        ),
      ];
      final mapped = EnrichClient.mapFacesToOriginalSpace(faces, 3000, 3000);
      // s = 1280/3000 = 0.4267; midW = midH = (3000*0.4267).round() = 1280
      // sx = 3000/1280 = 2.34375; sy = 3000/1280 = 2.34375
      expect(mapped.length, 1);
      expect(mapped[0].bboxMid[0], closeTo(100.0 * 3000 / 1280, 1e-6));
      expect(mapped[0].bboxMid[1], closeTo(200.0 * 3000 / 1280, 1e-6));
      expect(mapped[0].bboxMid[2], closeTo(500.0 * 3000 / 1280, 1e-6));
      expect(mapped[0].bboxMid[3], closeTo(600.0 * 3000 / 1280, 1e-6));
      expect(mapped[0].vec, faces[0].vec); // vec 不动
      expect(mapped[0].cropB64, ''); // crop 不动
    });

    test('非正方形 4000×3000：sx≠sy，非整数 mid', () {
      // s = 1280/4000 = 0.32; midW = (4000*0.32).round() = 1280; midH = (3000*0.32).round() = 960
      // sx = 4000/1280 = 3.125; sy = 3000/960 = 3.125
      final faces = [
        EnrichFace(
          bboxMid: [100.0, 100.0, 200.0, 200.0],
          score: 0.9,
          vec: faceVec(),
          cropB64: 'abc',
          eyeRatio: 0.5,
        ),
      ];
      final mapped = EnrichClient.mapFacesToOriginalSpace(faces, 4000, 3000);
      expect(mapped[0].bboxMid[0], closeTo(100.0 * 4000 / 1280, 1e-6));
      expect(mapped[0].bboxMid[1], closeTo(100.0 * 3000 / 960, 1e-6));
      expect(mapped[0].bboxMid[2], closeTo(200.0 * 4000 / 1280, 1e-6));
      expect(mapped[0].bboxMid[3], closeTo(200.0 * 3000 / 960, 1e-6));
    });

    test('3000+ 原图往返精度：原图→中图→原图 bbox 误差 <1px', () {
      // 原图 3264×2448（典型手机照片）
      // s = 1280/3264 = 0.39216; midW = (3264*0.39216).round() = 1280; midH = (2448*0.39216).round() = 960
      // sx = 3264/1280 = 2.55; sy = 2448/960 = 2.55
      const origW = 3264, origH = 2448;
      // 中图空间一个 bbox（假设检测到的脸在 mid 图 (320, 240, 640, 480)）
      final midBbox = [320.0, 240.0, 640.0, 480.0];
      final faces = [
        EnrichFace(
          bboxMid: midBbox,
          score: 0.9,
          vec: faceVec(),
          cropB64: '',
          eyeRatio: 0.3,
        ),
      ];
      final mapped = EnrichClient.mapFacesToOriginalSpace(faces, origW, origH);
      // 期望原图空间：320*3264/1280=816, 240*2448/960=612, 640*3264/1280=1632, 480*2448/960=1224
      expect(mapped[0].bboxMid[0], closeTo(816.0, 1.0));
      expect(mapped[0].bboxMid[1], closeTo(612.0, 1.0));
      expect(mapped[0].bboxMid[2], closeTo(1632.0, 1.0));
      expect(mapped[0].bboxMid[3], closeTo(1224.0, 1.0));
    });

    test('空列表 → 返回同引用（无分配）', () {
      final empty = <EnrichFace>[];
      final mapped = EnrichClient.mapFacesToOriginalSpace(empty, 3000, 2000);
      expect(identical(mapped, empty), isTrue);
    });

    test('#384 零维度坏行守卫：width/height=0 → 原样返回不产生 NaN', () {
      // computeEnrichTodo 放行 width/height=0 的坏行；0 作除数时
      // s=Infinity、midW=0、sx=NaN——修前 bbox 全变 NaN 入库。
      final faces = [
        EnrichFace(
          bboxMid: [100.0, 200.0, 500.0, 600.0],
          score: 0.9,
          vec: faceVec(),
          cropB64: '',
          eyeRatio: 0.3,
        ),
      ];
      final mapped = EnrichClient.mapFacesToOriginalSpace(faces, 0, 0);
      expect(mapped.length, 1);
      expect(mapped[0].bboxMid[0], 100.0);
      expect(mapped[0].bboxMid[3], 600.0);
      // 负维度同样走守卫
      final mapped2 = EnrichClient.mapFacesToOriginalSpace(faces, -10, 20);
      expect(mapped2[0].bboxMid[2], 500.0);
    });

    test('partial 含 face: 前缀条目照常传递', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_face_partial');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        final resp = faceResp(faces: null);
        resp['partial'] = ['ocr:timeout', 'face:connection refused'];
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(resp));
        await req.response.close();
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
      );
      final r = await client.enrichOne(
        photoId: 'p_face_partial',
        uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
        width: 100,
        height: 100,
      );
      expect(r.partial, contains('face:connection refused'));
      expect(r.partial, contains('ocr:timeout'));
      expect(r.faces, isEmpty); // faces=null 时仍空
      await server.close();
      dir.deleteSync(recursive: true);
    });

    test('body read timeout: 响应体读取超时抛 TimeoutException', () async {
      final dir = Directory.systemTemp.createTempSync('enrich_body_timeout');
      final img = File('${dir.path}/t.jpg');
      img.writeAsBytesSync(List<int>.generate(100, (i) => i & 0xFF));
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await req.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
        // 接收请求但不关闭响应体，模拟 body 读取挂起
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"ok":');
        // 不 close，body 不完整 → join() 永远等不到结束
      });
      final client = EnrichClient(
        url: 'http://127.0.0.1:${server.port}/api/v1/enrich',
        token: 't',
        timeout: const Duration(milliseconds: 100), // 极短超时
      );
      await expectLater(
        client.enrichOne(
          photoId: 'p_body_timeout',
          uploadBytes: Uint8List.fromList(img.readAsBytesSync()),
          width: 100,
          height: 100,
        ),
        throwsA(isA<TimeoutException>()),
      );
      await server.close();
      dir.deleteSync(recursive: true);
    }, timeout: const Timeout(Duration(seconds: 5)));
  });
}

int _indexOf(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

bool _startsWith(List<int> data, List<int> prefix) =>
    data.length >= prefix.length &&
    _indexOf(data.sublist(0, prefix.length), prefix) == 0;

List<List<int>> _splitBytes(List<int> data, List<int> delim) {
  final out = <List<int>>[];
  var start = 0;
  while (true) {
    final i = _indexOf(data.sublist(start), delim);
    if (i < 0) {
      out.add(data.sublist(start));
      return out;
    }
    out.add(data.sublist(start, start + i));
    start += i + delim.length;
  }
}
// ── Task 3a: faces 解析 + 缩放数学 ──
