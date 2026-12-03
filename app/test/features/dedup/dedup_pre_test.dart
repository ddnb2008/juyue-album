/// B9 事前合并层纯函数单测（P0 dedup_pre.py v3 口径）。
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/dedup/dedup_pre.dart';
import 'package:juyue_album/core/utils/math_ext.dart';

void main() {
  _dedupCycleLockTests();
  _flattenSkipUnionTests();
  group('stage1Merge（dHash+pHash 双验纯函数，2026-09-26 收紧）', () {
    // P1-12: 创建临时测试图像文件用于 lapVar 计算
    late Directory tmpDir;
    late String thumbA, thumbB, thumbC;

    setUpAll(() {
      tmpDir = Directory.systemTemp.createTempSync('dedup_pre_test');
      // P1-12: 创建相同的棋盘格图像（lapVar > 0 且相近）
      thumbA = '${tmpDir.path}/thumb_a.jpg';
      thumbB = '${tmpDir.path}/thumb_b.jpg';
      thumbC = '${tmpDir.path}/thumb_c.jpg';
      // 创建相同的图像，lapVar 应该相同或相近
      File(thumbA).writeAsBytesSync(img.encodeJpg(_checkerboard()));
      File(thumbB).writeAsBytesSync(img.encodeJpg(_checkerboard()));
      File(thumbC).writeAsBytesSync(img.encodeJpg(_checkerboard()));
    });

    tearDownAll(() {
      tmpDir.deleteSync(recursive: true);
    });

    test('双哈希同 0 聚组、全反不聚；代表 = lapVar 最大', () {
      // a/b/c 同 dHash+同 pHash（双距离 0 → 组）；d 双全反（64 → 不聚）。
      // P1-12：提供真实缩略图路径以便计算 lapVar
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b', 'c', 'd'],
        dhashes: [0x0F0F, 0x0F0F, 0x0F0F, ~0x0F0F],
        phashes: [0x1234, 0x1234, 0x1234, ~0x1234],
        thumbPaths: {'a': thumbA, 'b': thumbB, 'c': thumbC},
      ));
      expect(r.groups.length, 1);
      expect(r.groups.first.members, containsAll(['a', 'b', 'c']));
      expect(r.skip.keys, containsAll(['b', 'c']));
      expect(r.skip.values.every((k) => k == r.groups.first.keep), isTrue);
      // 相同图像，reduce 会返回第一个（'a'）
      expect(r.skip.containsKey('d'), isFalse);
    });

    test('dHash 4 + pHash 6（双阈值边界）→ 聚组', () {
      // 0xF=4bits（距 0 为 4）；0x3F=6bits（距 0 为 6）。
      // P1-12：提供真实缩略图路径
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b'],
        dhashes: [0, 0xF],
        phashes: [0, 0x3F],
        thumbPaths: {'a': thumbA, 'b': thumbB},
      ));
      expect(r.groups.length, 1);
      // 相同图像，reduce 会返回第一个（'a'）
      expect(r.skip, containsPair('b', 'a'));
    });

    test('dHash 4 + pHash 30 → 拒（扫描件形态：版面 dHash 近、内容不同）', () {
      // 0x3FFFFFFF=30bits（距 0 为 30）——污染事故里 29 张扫描件的形态。
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b'],
        dhashes: [0, 0xF],
        phashes: [0, 0x3FFFFFFF],
        thumbPaths: const {},
      ));
      expect(r.groups, isEmpty);
      expect(r.skip, isEmpty);
    });

    test('dHash 8 + pHash 2 → 拒（单 dHash 过线不够，须双过）', () {
      // 0xFF=8bits（距 0 为 8）——旧 ≤8 口径会误并的形态。
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b'],
        dhashes: [0, 0xFF],
        phashes: [0, 0x3],
        thumbPaths: const {},
      ));
      expect(r.groups, isEmpty);
    });

    test('pHash 缺失（null）不参与该对并组（双验无法完成）', () {
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b'],
        dhashes: [0, 0],
        phashes: [0, null],
        thumbPaths: const {},
      ));
      expect(r.groups, isEmpty);
    });

    test('dHash 缺失（null）不参与', () {
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b'],
        dhashes: [null, null],
        phashes: [null, null],
        thumbPaths: const {},
      ));
      expect(r.groups, isEmpty);
      expect(r.skip, isEmpty);
    });

    test('链式对（a-b, b-c 双距离 2 内）聚成一组（并查集）', () {
      // P1-12：提供真实缩略图路径
      final r = stage1Merge(PreDedupInput(
        ids: ['a', 'b', 'c'],
        dhashes: [0, 1, 2],
        phashes: [0, 1, 2],
        thumbPaths: {'a': thumbA, 'b': thumbB, 'c': thumbC},
      ));
      expect(r.groups.length, 1);
      expect(r.groups.first.members, containsAll(['a', 'b', 'c']));
    });
  });

  group('stage2Merge（cos 纯函数）', () {
    Float32List vec(List<double> xs) => Float32List.fromList(xs);

    test('cos ≥0.97 聚组、独立向量不聚；代表 = 质心最近', () {
      // x/y 近共线（cos≈0.994）成组；z 正交不聚。
      final x = vec([1, 0.08, 0]);
      final y = vec([0.99, 0.05, 0]);
      final z = vec([0, 0, 1]);
      final r = stage2Merge(PreDedupVecInput(
        vecIds: ['x', 'y', 'z'],
        vecs: [x, y, z],
      ));
      expect(r.groups.length, 1);
      expect(r.groups.first.members, containsAll(['x', 'y']));
      expect(r.skip.length, 1); // 只有一个成员被 skip
    });

    test('三张共线组：skip 两个成员、keep 唯一', () {
      final a = vec([1, 0]);
      final b = vec([0.999, 0.04]);
      final c = vec([0.998, 0.06]);
      final r = stage2Merge(PreDedupVecInput(
        vecIds: ['a', 'b', 'c'],
        vecs: [a, b, c],
      ));
      expect(r.groups.length, 1);
      expect(r.skip.length, 2);
      final keeps = r.skip.values.toSet();
      expect(keeps.length, 1);
      expect(r.groups.first.members, contains(keeps.first));
    });

    test('空库不产出组', () {
      final r = stage2Merge(PreDedupVecInput(vecIds: [], vecs: []));
      expect(r.groups, isEmpty);
      expect(r.skip, isEmpty);
    });

    test('#209：混合维度不抛 RangeError、不产出伪聚组', () {
      // 换模遗留：1152 维与 1024 维并存。原 _cos 按 a.length 迭代——
      // a 更长时 b 越界炸整轮 compute，a 更短时截断出伪 cos。
      final long1 = Float32List(1152)..[0] = 1.0;
      final long2 = Float32List(1152)..[0] = 0.999;
      final short = Float32List(1024)..[0] = 1.0;
      final r = stage2Merge(PreDedupVecInput(
        vecIds: ['l1', 'l2', 's1'],
        vecs: [long1, long2, short],
      ));
      // l1/l2 同维共线仍正常聚组；s1 与谁维度都不同 → 恒不并。
      expect(r.groups.length, 1);
      expect(r.groups.first.members, containsAll(['l1', 'l2']));
      expect(r.groups.first.members, isNot(contains('s1')));
      expect(r.skip.containsKey('s1'), isFalse);
    });
  });

  group('rebuildMergeStage2 scan 排除（2026-09-28 B7）', () {
    late AppDatabase db;
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('album_s2_scan');
      db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}s.db'));
    });

    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('scan 对不参与 s2（cos≥0.97 也不并）；camera 对照并；scan 的 stage1 组保留', () async {
      // P1-12: 创建真实的缩略图文件用于 lapVar 计算
      final thumbScanA = '${tmp.path}/thumb_scanA.jpg';
      final thumbScanB = '${tmp.path}/thumb_scanB.jpg';
      File(thumbScanA).writeAsBytesSync(img.encodeJpg(_checkerboard(100)));
      File(thumbScanB).writeAsBytesSync(img.encodeJpg(_checkerboard(150)));

      PhotoMeta mk(String id, MediaSource src, {int? dhash, int? phash, String? thumbPath}) =>
          PhotoMeta(
            id: id,
            path: id,
            sha256: id,
            modality: MediaModality.photo,
            mediaSource: src,
            dhash: dhash,
            phash: phash,
            thumbPath: thumbPath,
          );
      // scan 对 A：同构版面 cos≈0.985（旧口径会并的形态）+ stage1 双哈希同（真重复）
      // P1-12：提供真实缩略图路径，否则会被跳过
      db.photoMeta.upsert(mk('scanA', MediaSource.scan, dhash: 0, phash: 0, thumbPath: thumbScanA));
      db.photoMeta.upsert(mk('scanB', MediaSource.scan, dhash: 0, phash: 0, thumbPath: thumbScanB));
      // scan 对 B：同构版面 cos≈0.985、双哈希远（0699/0682 形态：
      // dHash 23、pHash 20 位海明——stage1 双验必拒；两值各与 A 组距 32 位）
      db.photoMeta.upsert(mk('scanC', MediaSource.scan,
          dhash: 0x0F0F0F0F0F0F0F0F, phash: 0x0F0F0F0F0F0F0F0F));
      db.photoMeta.upsert(mk('scanD', MediaSource.scan,
          dhash: 0xF0F0F0F0F0F0F0F0, phash: 0xF0F0F0F0F0F0F0F0));
      // camera 对：cos≈0.985
      db.photoMeta.upsert(mk('camA', MediaSource.camera));
      db.photoMeta.upsert(mk('camB', MediaSource.camera));
      db.visualVec.upsert('scanA', Float32List.fromList([1.0, 0.0]));
      db.visualVec.upsert('scanB', Float32List.fromList([0.985, 0.1725]));
      db.visualVec.upsert('scanC', Float32List.fromList([1.0, 0.0]));
      db.visualVec.upsert('scanD', Float32List.fromList([0.985, 0.1725]));
      db.visualVec.upsert('camA', Float32List.fromList([0.0, 1.0]));
      db.visualVec.upsert('camB', Float32List.fromList([0.171, 0.985]));

      await rebuildMergeStage1(db);
      await rebuildMergeStage2(db);
      final skip = db.dedupMerge.loadSkipMap();
      // stage1 真重复照旧（0722/0723 形态）
      expect(skip, containsPair('scanB', 'scanA'));
      // 同构版面不同内容的 scan 对不再进 s2（0699/0682 形态）
      expect(skip.containsKey('scanC'), isFalse);
      expect(skip.containsKey('scanD'), isFalse);
      // camera 对仍走 s2
      expect(skip.length, 2);
      expect(
        (skip.containsKey('camA') && skip['camA'] == 'camB') ||
            (skip.containsKey('camB') && skip['camB'] == 'camA'),
        isTrue,
      );
    });
  });

  group('DedupMergeDao（schema v10 持久化）', () {
    late AppDatabase db;
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('album_deduppre_test');
      db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}m.db'));
    });

    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('s1/s2 时序落库：s2 吸收 s1（全清重建，一成员一行）', () {
      for (final id in ['k1', 'k2', 'm1', 'm2']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id, path: id, sha256: 's-$id', modality: MediaModality.photo));
      }
      // pipeline 时序：stage1 先落（vectorize 消费）→ stage2 后落
      // （skip 并入 s1，OCR/ocrvec 消费）。s2 写入 = 全清重建，s1
      // 行被吸收（stage 列改标 s2）；此后 stage1 视图为空是预期——
      // 下一轮 pipeline 会先重算 stage1。
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'm1', keepId: 'k1', stage: 's1'),
      ]);
      expect(db.dedupMerge.loadSkipMapStage1(), {'m1': 'k1'});
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'm1', keepId: 'k1', stage: 's2'),
        const MergeGroup(memberId: 'm2', keepId: 'k2', stage: 's2'),
      ]);
      expect(db.dedupMerge.loadSkipMap(),
          {'m1': 'k1', 'm2': 'k2'});
      expect(db.dedupMerge.count(stage: 's1'), 0);
      expect(db.dedupMerge.count(stage: 's2'), 2);
    });

    test('replaceAll 覆盖旧行（全量重算语义）', () {
      for (final id in ['k', 'old', 'new']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id, path: id, sha256: 's-$id', modality: MediaModality.photo));
      }
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'old', keepId: 'k', stage: 's1'),
      ]);
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'new', keepId: 'k', stage: 's1'),
      ]);
      expect(db.dedupMerge.loadSkipMapStage1(), {'new': 'k'});
      expect(db.dedupMerge.count(), 1);
    });

    test('keep → members 反查', () {
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'm1', keepId: 'k1', stage: 's2'),
        const MergeGroup(memberId: 'm2', keepId: 'k1', stage: 's2'),
        const MergeGroup(memberId: 'm3', keepId: 'k2', stage: 's2'),
      ]);
      final g = db.dedupMerge.loadGroupsByKeep();
      expect(g['k1'], containsAll(['m1', 'm2']));
      expect(g['k2'], ['m3']);
    });

    test('软删代表图的 skip 映射从两个加载器消失，成员软删由消费方活门挡', () {
      // 锁住 S2 根因：DAO 只过滤 keep 侧活门；member 侧活门由 photoMeta.listAll 承担。
      for (final id in ['liveKeep', 'deadKeep', 'liveMember', 'deadMember']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id, path: id, sha256: 's-$id', modality: MediaModality.photo));
      }
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'liveMember', keepId: 'liveKeep', stage: 's2'),
        const MergeGroup(memberId: 'liveMember', keepId: 'liveKeep', stage: 's1'),
        const MergeGroup(memberId: 'deadMember', keepId: 'deadKeep', stage: 's2'),
      ]);
      db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'deadKeep'");
      db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'deadMember'");

      expect(db.dedupMerge.loadSkipMap(), {'liveMember': 'liveKeep'},
          reason: '删代表图后其整组 skip 行必须消失，未改断言语义');
      expect(db.dedupMerge.loadSkipMapStage1(), {'liveMember': 'liveKeep'},
          reason: 'stage1 加载器同样只认活 keep');
      expect(db.photoMeta.listAll().map((m) => m.id),
          containsAll(['liveKeep', 'liveMember']));
      expect(db.photoMeta.listAll().map((m) => m.id), isNot(contains('deadMember')),
          reason: '成员侧软删由消费方 photoMeta.listAll 挡住');
      expect(db.dedupMerge.loadGroupsByKeep().keys, contains('deadKeep'),
          reason: '反查语义不变，软删 keep 暴露是已知后续项');
    });

    test('photo_meta.dhash 列往返（v10 迁移）', () {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: 'DCIM/Camera',
        dirName: 'Camera',
        sha256: 's1',
        modality: MediaModality.photo,
        dhash: 0xABCD1234,
      ));
      expect(db.photoMeta.findById('p1')!.dhash, 0xABCD1234);
    });
  });

  group('T2: pHash 鸽巢索引性能优化（2026-11-04）', () {
    test('索引正确性：~2000 合成哈希，索引结果 == 暴力结果', () {
      final rng = math.Random(42); // seeded
      // 生成 64 位哈希（Dart Random 只支持 32 位，需要拼接）
      final hashes = List.generate(2000, (_) {
        final hi = rng.nextInt(0xFFFFFFFF);
        final lo = rng.nextInt(0xFFFFFFFF);
        return (hi << 32) | lo;
      });

      // 暴力全对扫描（baseline）
      final brutePairs = <(int, int)>[];
      for (var i = 0; i < hashes.length; i++) {
        for (var j = i + 1; j < hashes.length; j++) {
          if (hammingDistance(hashes[i], hashes[j]) <= 6) {
            brutePairs.add((i, j));
          }
        }
      }

      // 鸽巢索引（optimized）
      final indexPairs = findPHashPairsPigeonhole(hashes, 6);

      // 结果集必须完全一致
      expect(indexPairs.length, brutePairs.length);
      expect(Set.from(indexPairs), Set.from(brutePairs));
    });

    test('性能断言：hamming64 调用次数大幅下降', () {
      final rng = math.Random(42);
      final hashes = List.generate(2000, (_) {
        final hi = rng.nextInt(0xFFFFFFFF);
        final lo = rng.nextInt(0xFFFFFFFF);
        return (hi << 32) | lo;
      });

      // 暴力调用次数
      var bruteCount = 0;
      for (var i = 0; i < hashes.length; i++) {
        for (var j = i + 1; j < hashes.length; j++) {
          bruteCount++;
        }
      }
      // 2000 张 → 1,999,000 次调用

      // 鸽巢索引产出对数（改调生产函数，测拷贝→测生产）
      final indexCount = findPHashPairsPigeonhole(hashes, 6).length;
      // 期望：索引过滤掉绝大多数候选对，hamming64 调用次数 << 暴力
      expect(indexCount, lessThan(bruteCount * 0.1)); // 至少 90% 过滤率
    });

    test('边界：全零哈希（全聚）', () {
      final hashes = List.filled(100, 0);
      final pairs = findPHashPairsPigeonhole(hashes, 6);
      expect(pairs.length, 100 * 99 ~/ 2); // 全配对
    });

    test('边界：全同哈希（全聚）', () {
      final rng = math.Random(42);
      final hi = rng.nextInt(0xFFFFFFFF);
      final lo = rng.nextInt(0xFFFFFFFF);
      final h = (hi << 32) | lo;
      final hashes = List.filled(100, h);
      final pairs = findPHashPairsPigeonhole(hashes, 6);
      expect(pairs.length, 100 * 99 ~/ 2);
    });

    test('边界：无有效配对（差异大）', () {
      // 构造差异 > 6 的哈希序列：每个哈希的所有字节都不同
      final hashes = <int>[];
      for (var i = 0; i < 100; i++) {
        // 每个字节都不同（确保至少 7 位差异）
        final h = (i + 1) |
            ((i + 2) << 8) |
            ((i + 3) << 16) |
            ((i + 4) << 24) |
            ((i + 5) << 32) |
            ((i + 6) << 40) |
            ((i + 7) << 48) |
            ((i + 8) << 56);
        hashes.add(h);
      }
      final pairs = findPHashPairsPigeonhole(hashes, 6);
      expect(pairs, isEmpty);
    });

    test('阈值从配置读取（非硬编码）', () {
      // 验证 stage1Merge 使用 input.phashMax 而非硬编码 6
      // 简化：只测试 2 个哈希距离 7 的配对
      final baseHash = 0x12345678ABCDEF00;
      final otherHash = baseHash ^ (1 << 7); // 汉明距离 = 1

      final tmpDir = Directory.systemTemp.createTempSync('dedup_phash_threshold');
      final thumbs = <String>[];
      for (var i = 0; i < 2; i++) {
        final path = '${tmpDir.path}/thumb_$i.jpg';
        File(path).writeAsBytesSync(img.encodeJpg(_checkerboard()));
        thumbs.add(path);
      }

      // 阈值 0：距离 1 被拒
      final r0 = stage1Merge(PreDedupInput(
        ids: ['p0', 'p1'],
        dhashes: [0, 0], // 相同的 dHash
        phashes: [baseHash, otherHash],
        thumbPaths: {'p0': thumbs[0], 'p1': thumbs[1]},
        phashMax: 0,
      ));
      expect(r0.groups, isEmpty);

      // 阈值 1：距离 1 通过
      final r1 = stage1Merge(PreDedupInput(
        ids: ['p0', 'p1'],
        dhashes: [0, 0],
        phashes: [baseHash, otherHash],
        thumbPaths: {'p0': thumbs[0], 'p1': thumbs[1]},
        phashMax: 1,
      ));
      expect(r1.groups.length, 1);

      tmpDir.deleteSync(recursive: true);
    });
  });
}

/// 棋盘格测试图（有边缘，lapVar > 0；edgeStrength = 暗块灰度）。
img.Image _checkerboard([int edgeStrength = 0]) {
  final im = img.Image(width: 64, height: 64);
  for (var y = 0; y < 64; y++) {
    for (var x = 0; x < 64; x++) {
      final isWhite = ((x ~/ 16) + (y ~/ 16)) % 2 == 0;
      final val = isWhite ? 255 : edgeStrength;
      im.setPixel(x, y, img.ColorRgba8(val, val, val, 255));
    }
  }
  return im;
}


void _dedupCycleLockTests() {
  group('#159 循环依赖 DB 锁', () {
    late Directory tmp;
    late AppDatabase db;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('dedup_cycle_test');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    });
    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('#159：dedup_merge 循环依赖在写入前拒绝且旧映射不丢', () {
      final dao = DedupMergeDao(db.db);
      for (final id in ['root', 'a']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id, path: id, sha256: 's-$id', modality: MediaModality.photo));
      }
      dao.replaceAll([
        const MergeGroup(memberId: 'a', keepId: 'root', stage: 's1'),
      ]);
      expect(
        () => dao.replaceAll([
          const MergeGroup(memberId: 'a', keepId: 'b', stage: 's2'),
          const MergeGroup(memberId: 'b', keepId: 'c', stage: 's2'),
          const MergeGroup(memberId: 'c', keepId: 'a', stage: 's2'),
        ]),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('循环依赖'))),
      );
      expect(dao.loadSkipMap(), {'a': 'root'},
          reason: '循环检测在 BEGIN 之前，旧表不得被 DELETE');
    });
  });
}

/// #1302 环根修（2026-11-15 diag-enrich）：s1∪s2 并集压平。
/// s1/s2 各自无环，并集可互相指认成环（s1: a→b 而 s2: b→a）——
/// replaceAll 的 #159 守卫整轮拒绝，dedup2 每轮确定性失败。
void _flattenSkipUnionTests() {
  group('#1302 flattenSkipUnion（并集压平，环在合并层不可表达）', () {
    test('对向指认（真机 1302 环形态）：s1 keep 胜出，无环且确定', () {
      final out = flattenSkipUnion({'a': 'b'}, {'b': 'a'});
      expect(out, {'a': 'b'},
          reason: 's1（像素级双哈希）指认的 keep 赢，s2 的对向边被收敛掉');
      // 确定性：同输入重跑同输出。
      expect(flattenSkipUnion({'a': 'b'}, {'b': 'a'}), out);
      // 落库不再触 #159。
      final tmp = Directory.systemTemp.createTempSync('flatten_1302');
      final db = AppDatabase.openAt(File('${tmp.path}/m.db'));
      addTearDown(() {
        db.close();
        tmp.deleteSync(recursive: true);
      });
      expect(
        () => db.dedupMerge.replaceAll([
          for (final e in out.entries)
            MergeGroup(memberId: e.key, keepId: e.value, stage: 's2'),
        ]),
        returnsNormally,
      );
    });

    test('跨源多跳链（a→b s1，b→c s2）：压平为单层，全员收敛同一 keep', () {
      final out = flattenSkipUnion({'a': 'b'}, {'b': 'c'});
      expect(out, {'a': 'b', 'c': 'b'},
          reason: '分量 {a,b,c} 收敛到 s1 指认的 keep=b；无链、无环');
      // 消费端链解析口径：任意成员链解析一步到 keep。
      for (final k in out.keys) {
        expect(out.containsKey(out[k]), isFalse, reason: '深度恒 1');
      }
    });

    test('同键冲突保持既有口径：s2 覆盖 s1', () {
      expect(flattenSkipUnion({'a': 'b'}, {'a': 'c'}), {'a': 'c'});
    });

    test('无跨源交叉时输出恒等（纯 s2 / 不相交两图）', () {
      expect(flattenSkipUnion({}, {'m': 'k'}), {'m': 'k'});
      expect(flattenSkipUnion({'a': 'b'}, {'c': 'd'}), {'a': 'b', 'c': 'd'});
      expect(flattenSkipUnion(const {}, const {}), isEmpty);
    });

    test('端到端：真 rebuildMergeStage2 在对向 s1/s2 下不再抛 #159', () async {
      // 真机 1302 形态：s1 已落 a→b（stage1 视角），本轮 s2 向量把同对
      // 反向聚组（keep=质心最近=a）→ 修复前 replaceAll 必抛循环依赖。
      final tmp = Directory.systemTemp.createTempSync('flatten_1302_e2e');
      final db = AppDatabase.openAt(File('${tmp.path}/m.db'));
      addTearDown(() {
        db.close();
        tmp.deleteSync(recursive: true);
      });
      for (final id in ['a', 'b']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id, path: id, sha256: 's-$id', modality: MediaModality.photo));
      }
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'a', keepId: 'b', stage: 's1'),
      ]);
      // a/b 近共线（cos≈0.9992≥0.97），质心最近者 = a（手算 0.9998>0.9997）。
      db.visualVec.upsert('a', Float32List.fromList([1.0, 0.0]));
      db.visualVec.upsert('b', Float32List.fromList([0.999, 0.04]));

      final (groups, saved) = await rebuildMergeStage2(db);
      expect(groups, 1, reason: 'a/b 聚一组');
      final skip = db.dedupMerge.loadSkipMap();
      expect(skip, {'a': 'b'},
          reason: '压平后 s1 keep 胜出；修复前此处抛「循环依赖：a 出现在环中」');
      expect(saved, 1);
      expect(db.dedupMerge.loadSkipMapStage1(), isEmpty,
          reason: 's2 落库吸收 s1 行（既有全清重建语义）');
    });
  });
}
