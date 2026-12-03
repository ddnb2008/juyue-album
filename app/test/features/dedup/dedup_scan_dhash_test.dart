/// P1（助手内部性能批 2026-11-30）：查重扫描复用入库 dHash——有入库值的行
/// 不再解码缩略图；缺入库值的行照旧解码；两条路径同源（同一 computeDhash）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:juyue_album/core/utils/img_hash.dart';
import 'package:juyue_album/features/dedup/dedup_service.dart';

void main() {
  // scanDedup 的 debugPrint 计时行走 foundation；binding 先行初始化。
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late String thumbA;
  late String thumbB;
  setUp(() {
    // 真实 jpg 夹具（tall_thumb_migration_test 做法）：渐变图写进系统 temp
    // 下的唯一目录；两份逐字节相同的拷贝供两个 id 使用。
    tmp = Directory.systemTemp.createTempSync('dedup_scan_dhash_test');
    final image = img.Image(width: 64, height: 64);
    for (var y = 0; y < 64; y++) {
      for (var x = 0; x < 64; x++) {
        image.setPixelRgb(x, y, (x * 4) & 0xFF, (y * 4) & 0xFF, 128);
      }
    }
    final bytes = Uint8List.fromList(img.encodeJpg(image, quality: 90));
    thumbA = '${tmp.path}/thumb_a.jpg';
    thumbB = '${tmp.path}/thumb_b.jpg';
    File(thumbA).writeAsBytesSync(bytes);
    File(thumbB).writeAsBytesSync(bytes);
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  // 两行 pHash 相距 64 位（> 6）：配对域含这两行，但 pHash 不出力，成组只能靠 dHash。
  const farApart = [0x0000000000000000, 0xFFFFFFFFFFFFFFFF];

  DedupReport scan(List<String> ids, Map<String, String> thumbPaths,
          {Map<String, int> dhashes = const {}}) =>
      scanDedup(DedupInput(
        ids: ids,
        phashes: farApart,
        vecIds: [],
        vecs: [],
        thumbPaths: thumbPaths,
        dhashes: dhashes,
      ));

  test('入库 dHash 命中时不解码：缩略图路径不存在仍得到 dHash 重复组', () {
    // 两条记录 dhash 汉明距 1 ≤ 4、pHash 不出力（相距 64）、缩略图路径不存在。
    const missing = {'a': '/nonexistent/a.jpg', 'b': '/nonexistent/b.jpg'};
    final r = scan(['a', 'b'], missing, dhashes: {
      'a': 0x0123456789ABCDEF,
      'b': 0x0123456789ABCDEE,
    });
    expect(r.dupGroups, hasLength(1));
    expect(r.dupGroups.single.members, ['a', 'b']);
    expect(r.simGroups, isEmpty);
    // 对照：无入库值且缩略图缺失 → 无该路证据，不成组（独立 id，避开 isolate 级缓存）。
    final control = scan(['c', 'd'], {'c': missing['a']!, 'd': missing['b']!});
    expect(control.dupGroups, isEmpty);
  });

  test('缺入库 dHash 的行照旧解码缩略图（真实 jpg 夹具）', () {
    // 同一张 jpg 两个 id、dhashes 为空 → 解码得到相同 dHash ⇒ 1 个 dupGroup。
    final r = scan(['a', 'b'], {'a': thumbA, 'b': thumbB});
    expect(r.dupGroups, hasLength(1));
    expect(r.dupGroups.single.members, ['a', 'b']);
    // 对照：缩略图路径不存在时无该路证据（独立 id，避开 isolate 级解码缓存）。
    final control = scan(['c', 'd'], {
      'c': '${tmp.path}/missing_c.jpg',
      'd': '${tmp.path}/missing_d.jpg',
    });
    expect(control.dupGroups, isEmpty);
  });

  test('同一张缩略图：解码得到的 dHash 与入库值逐位相同', () {
    // 入库侧（preprocessor._computeHashesFromThumb）= computeDhash(img.decodeImage(bytes))；
    // 扫描侧 = dhashOfThumb(path)。两条路径同源，锁逐位相同。
    final bytes = File(thumbA).readAsBytesSync();
    final ingestSide = computeDhash(img.decodeImage(bytes)!);
    final scanSide = dhashOfThumb(thumbA);
    expect(ingestSide, isNotNull);
    expect(scanSide, isNotNull);
    expect(scanSide, ingestSide);
    // 入库值走快路径与解码走慢路径，都能让同一张缩略图的两个 id 成组。
    final fast = scan(['e', 'f'], {
      'e': '${tmp.path}/missing_e.jpg',
      'f': '${tmp.path}/missing_f.jpg',
    }, dhashes: {'e': ingestSide!, 'f': scanSide!});
    final slow = scan(['g', 'h'], {'g': thumbA, 'h': thumbB});
    expect(fast.dupGroups.single.members, ['e', 'f']);
    expect(slow.dupGroups.single.members, ['g', 'h']);
  });
}
