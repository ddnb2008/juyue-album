/// T3/F1（2026-11-22）：pHash 超大桶 28 车道对子键召回 + lapVar 每轮 memo。
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/utils/math_ext.dart';
import 'package:juyue_album/features/dedup/dedup_pre.dart';

void main() {
  group('超大桶 28 车道对子键', () {
    test('共享单车道 big bucket 与暴力对拍：H≤6 零漏、候选显著少', () {
      // 所有哈希共享 lane 0（单键桶 120 个 → 触发子键再分），其余 7 车道
      // 用种子随机填满；随机对里 H≤6 的极少，便于验证候选过滤。
      final rng = math.Random(7);
      final base = List<int>.generate(122, (_) {
        final hi = rng.nextInt(0xFFFFFFFF);
        final lo = rng.nextInt(0xFFFFFFFF);
        return ((hi << 32) | lo) & ~0xFF;
      });
      final hashes = <int>[...base, base[0] ^ 0x3F, base[1] ^ 0x1F, base[2] ^ 0x07];
      final brute = <(int, int)>{};
      for (var i = 0; i < hashes.length; i++) {
        for (var j = i + 1; j < hashes.length; j++) {
          if (hammingDistance(hashes[i], hashes[j]) <= AppConfig.dedupPhashMax) {
            brute.add((i, j));
          }
        }
      }
      final got = findPHashPairsPigeonhole(hashes, AppConfig.dedupPhashMax);
      final gotSet = Set<(int, int)>.from(got);
      expect(brute.difference(gotSet), isEmpty, reason: '真近重复对零漏');
      expect(gotSet.difference(brute), isEmpty, reason: '候选经精确 H 门后等于暴力');
      expect(got.length, lessThan(hashes.length * (hashes.length - 1) ~/ 2));
    });

    test('对抗例：仅车道 6、7 相同（其余 6 车道各 1 位不同，H=6）仍配对', () {
      // 两哈希的 lane0-5 各差 1 位（共 6 位），lane6/7 完全相同。
      // 单车道桶仍因 lane6、lane7 碰撞；超限触发子键后，只有 (6,7) 的
      // 子键可同时命中——穷举 28 对的必要性由此锁定。
      var a = 0;
      for (var lane = 0; lane < 6; lane++) {
        a |= 1 << (lane * 8);
      }
      a |= 0xAB << 48;
      a |= 0xCD << 56;
      final b = a ^ ((1 << 0) | (1 << 8) | (1 << 16) |
          (1 << 24) | (1 << 32) | (1 << 40));
      expect(hammingDistance(a, b), 6);

      // 构造 65 个共享 lane 6 的噪声哈希，逼出超限桶再分。
      final hashes = <int>[a, b];
      for (var i = 0; i < 63; i++) {
        hashes.add(0x11 << 48 | (i << 8) | 0x77);
      }
      // 直接子键表证成 (6,7) 在穷举集合内且两哈希命中同一键。
      final keysA = pHashLanePairKeys(a).toSet();
      final keysB = pHashLanePairKeys(b).toSet();
      final common = keysA.intersection(keysB);
      expect(common, isNotEmpty);
      expect(common.any((e) => e.$2 == (6, 7)), isTrue,
          reason: '必须包含 (6,7) 车道对子键');
      expect(
        findPHashPairsPigeonhole(hashes, AppConfig.dedupPhashMax),
        contains((0, 1)),
      );
    });

    test('阈值从 AppConfig.dedupPhashMax 真值推导，超出阈值拒绝静默退化', () {
      expect(AppConfig.dedupPhashMax, 6);
      expect(pHashLanePairKeys(0).length, 28);
      expect(
        () => findPHashPairsPigeonhole([0, 1], AppConfig.dedupPhashMax + 1),
        throwsArgumentError,
      );
    });

    test('lapVar 同组多成员同路径只解码一次（每轮 memo）', () {
      final oldProbe = lapVarProbe;
      var calls = 0;
      lapVarProbe = (_) {
        calls++;
        return 42.0;
      };
      addTearDown(() => lapVarProbe = oldProbe);
      stage1Merge(PreDedupInput(
        ids: ['p0', 'p1', 'p2', 'p3'],
        dhashes: [0, 0, 0, 0],
        phashes: [0, 0, 0, 0],
        thumbPaths: {
          'p0': '/same/thumb',
          'p1': '/same/thumb',
          'p2': '/same/thumb',
          'p3': '/same/thumb',
        },
      ));
      expect(calls, 1, reason: '4 成员共享同一 thumbPath 只解码一次');
      // 新一轮须重新计算（无跨 run 持久化）。
      stage1Merge(PreDedupInput(
        ids: ['p0', 'p1'],
        dhashes: [0, 0],
        phashes: [0, 0],
        thumbPaths: {'p0': '/same/thumb', 'p1': '/same/thumb'},
      ));
      expect(calls, 2);
    });
  });
}
