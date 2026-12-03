/// P2-LAPVAR：清晰度（拉普拉斯方差）搬出查重隔离区、主 isolate 用引擎原生
/// 解码补算——纯函数参照锁、真实解码锁（棋盘 vs 渐变）、主 isolate 回填锁
/// （探针值／并列取前／缺路径为 0／真实文件／补算期间取消）、源码锁
/// （隔离区不再解码算清晰度）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/utils/img_hash.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart';

import '../../helpers/db_kit.dart';

/// 用 dart:ui 画一张 64x64 图并编码成 PNG（真实引擎编解码，不借 image 包）。
Future<Uint8List> renderPng(void Function(ui.Canvas) draw) async {
  final rec = ui.PictureRecorder();
  draw(ui.Canvas(rec));
  final pic = rec.endRecording();
  final img = await pic.toImage(64, 64);
  try {
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    img.dispose();
    pic.dispose();
  }
}

/// 64x64 黑白棋盘：4 像素方块，16x16 格。
void drawCheckerboard(ui.Canvas c) {
  final black = ui.Paint()..color = const ui.Color(0xFF000000);
  final white = ui.Paint()..color = const ui.Color(0xFFFFFFFF);
  for (var y = 0; y < 16; y++) {
    for (var x = 0; x < 16; x++) {
      c.drawRect(
        ui.Rect.fromLTWH((x * 4).toDouble(), (y * 4).toDouble(), 4, 4),
        (x + y).isEven ? black : white,
      );
    }
  }
}

/// 64x64 水平线性渐变（黑→白）：每行相同、沿 x 线性，拉普拉斯响应接近 0。
void drawGradient(ui.Canvas c) {
  final p = ui.Paint()
    ..shader = ui.Gradient.linear(
      const ui.Offset(0, 0),
      const ui.Offset(64, 0),
      [const ui.Color(0xFF000000), const ui.Color(0xFFFFFFFF)],
    );
  c.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), p);
}

void main() {
  // dedupScan 起 isolate、dart:ui 编解码都要 binding 先行初始化。
  TestWidgetsFlutterBinding.ensureInitialized();

  test('laplacianVariance：4x4 已知网格等于手写两遍参照，也等于手算值 459.5', () {
    const a = [
      [1.0, 5.0, 2.0, 8.0],
      [4.0, 9.0, 3.0, 7.0],
      [6.0, 1.0, 8.0, 2.0],
      [3.0, 7.0, 5.0, 1.0],
    ];
    // 参照：内点的 3x3 拉普拉斯，先均值再平方差（两遍式，与被测的 sum/sum2
    // 一遍式不同路）。
    final laps = <double>[];
    for (var y = 1; y < a.length - 1; y++) {
      for (var x = 1; x < a[y].length - 1; x++) {
        final lap = -4 * a[y][x] +
            a[y - 1][x] +
            a[y + 1][x] +
            a[y][x - 1] +
            a[y][x + 1];
        laps.add(lap);
      }
    }
    expect(laps, [-23.0, 14.0, 26.0, -21.0]);
    var mean = 0.0;
    for (final v in laps) {
      mean += v;
    }
    mean /= laps.length;
    var ref = 0.0;
    for (final v in laps) {
      ref += (v - mean) * (v - mean);
    }
    ref /= laps.length;
    expect(ref, 459.5);
    expect(laplacianVariance(a), closeTo(ref, 1e-9));
    expect(laplacianVariance(a), 459.5);
  });

  test('lapVarOfBytes：真实引擎解码——棋盘（锐）的方差大于渐变（糊），且都 ≥ 0；坏字节为 0',
      () async {
    final sharp = await lapVarOfBytes(await renderPng(drawCheckerboard));
    final blurred = await lapVarOfBytes(await renderPng(drawGradient));
    expect(sharp, greaterThanOrEqualTo(0));
    expect(blurred, greaterThanOrEqualTo(0));
    expect(sharp, greaterThan(blurred));
    // 非图像字节 → 0（与同步路径 lapVarOfThumb 同口径）。
    expect(await lapVarOfBytes(Uint8List.fromList([1, 2, 3])), 0);
  });

  test('主 isolate 回填：探针值进 lapVars、keep 取最大、并列取前；缺路径为 0；真实文件走原生解码；'
      '补算期间取消照旧停止', () async {
    PhotoMeta photo(String id, int phash, String? thumb) =>
        testPhotoMeta(id, thumbPath: thumb).copyWith(phash: phash);

    // 1) 探针路径：三组重复（同 pHash）+ 一张不重复——p1/p2 最大在后，
    //    p3/p4 并列，p5/p6 一方缺缩略图。
    // 四个 pHash 两两海明距 ≥ 32（阈值 6）：同组同值成对，跨组不成对。
    const hA = 0x0000000000000000, hB = 0xFFFFFFFFFFFFFFFF;
    const hC = 0x0F0F0F0F0F0F0F0F, hD = 0x00FF00FF00FF00FF;
    final db = tempDb();
    db.photoMeta.upsert(photo('p1', hA, 't/p1'));
    db.photoMeta.upsert(photo('p2', hA, 't/p2'));
    db.photoMeta.upsert(photo('p3', hB, 't/p3'));
    db.photoMeta.upsert(photo('p4', hB, 't/p4'));
    db.photoMeta.upsert(photo('p5', hC, 't/p5'));
    db.photoMeta.upsert(photo('p6', hC, null));
    db.photoMeta.upsert(photo('p7', hD, 't/p7'));
    const values = {
      't/p1': 1.0,
      't/p2': 3.0,
      't/p3': 2.0,
      't/p4': 2.0,
      't/p5': 0.5,
      't/p7': 99.0,
    };
    final asked = <String>[];
    sharpnessProbe = (path) async {
      asked.add(path);
      return values[path]!;
    };
    addTearDown(() => sharpnessProbe = null);

    final probed = await dedupScan(db);
    expect(probed.dupGroups, hasLength(3));
    final byMember = {
      for (final g in probed.dupGroups)
        for (final m in g.members) m: g,
    };
    expect(byMember['p1']!.lapVars, {'p1': 1.0, 'p2': 3.0});
    expect(byMember['p1']!.keep, 'p2');
    expect(byMember['p3']!.lapVars, {'p3': 2.0, 'p4': 2.0});
    expect(byMember['p3']!.keep, 'p3', reason: '并列取前（成员按字典序，前者胜）');
    expect(byMember['p5']!.lapVars, {'p5': 0.5, 'p6': 0.0});
    expect(byMember['p5']!.keep, 'p5');
    expect(asked.toSet(), {'t/p1', 't/p2', 't/p3', 't/p4', 't/p5'});
    expect(asked, hasLength(5), reason: '每个成员恰问一次；缺路径的 p6 与不成组的 p7 不问');

    // 2) 生产路径（探针为空）：真实缩略图文件走引擎原生解码，缺文件为 0。
    sharpnessProbe = null;
    final tmp = Directory.systemTemp.createTempSync('sharpness_fill_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final sharpFile = File('${tmp.path}/sharp.png')
      ..writeAsBytesSync(await renderPng(drawCheckerboard));
    final db2 = tempDb();
    db2.photoMeta.upsert(photo('q1', 0, sharpFile.path));
    db2.photoMeta.upsert(photo('q2', 0, '${tmp.path}/missing.png'));
    final real = await dedupScan(db2);
    final g = real.dupGroups.single;
    expect(g.members, ['q1', 'q2']);
    expect(g.lapVars['q1'], greaterThan(0));
    expect(g.lapVars['q2'], 0);
    expect(g.keep, 'q1');

    // 3) 补算期间取消：future 以「查重已停止」结束；旧补算收尾不得二次完成
    //    （二次完成＝监听里未处理异常，测试会红）；之后能重扫。
    final entered = Completer<void>();
    final gate = Completer<void>();
    sharpnessProbe = (path) async {
      if (!entered.isCompleted) entered.complete();
      await gate.future;
      return 1.0;
    };
    final db3 = tempDb();
    db3.photoMeta.upsert(photo('r1', 0, 't/r1'));
    db3.photoMeta.upsert(photo('r2', 0, 't/r2'));
    final pending = dedupScan(db3);
    final stopped = expectLater(pending, throwsA(isA<StateError>()));
    await entered.future; // 隔离区已回复、补算已开始
    cancelDedupScan();
    await stopped;
    gate.complete(); // 放行旧补算走到收尾
    await Future<void>.delayed(Duration.zero); // 微任务排空：旧补算收尾已跑完
    sharpnessProbe = (path) async => 1.0;
    final again = await dedupScan(db3);
    expect(again.dupGroups.single.keep, 'r1');
  });

  test('源码锁：scanDedup 隔离区不再解码缩略图算清晰度', () {
    final src =
        File('lib/features/dedup/dedup_service.dart').readAsStringSync();
    final start = src.indexOf('DedupReport scanDedup(DedupInput input) {');
    expect(start, greaterThanOrEqualTo(0), reason: '函数声明须在文件内');
    final end = src.indexOf('double _meanOf(');
    expect(end, greaterThan(start));
    final body = src.substring(start, end);
    expect(body, isNot(contains('lapVarOfThumb')));
    expect(body, isNot(contains('lapVarOfBytes')));
  });
}
