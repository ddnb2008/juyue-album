/// B7 增量指派单测。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/classify/cluster_service.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart'
    show resolveFingerprintGate;

Float32List _v(List<double> xs) {
  final n = math.sqrt(xs.fold<double>(0, (a, x) => a + x * x));
  return Float32List.fromList([for (final x in xs) x / n]);
}

void main() {
  test('近质心并入，远则新建', () {
    final cat = _v([1, 0, 0]);
    final dog = _v([0, 1, 0]);
    final cat2 = _v([0.95, 0.05, 0]);
    final res = assignIncremental(
      photoIds: ['p1', 'p2'],
      vectors: [cat2, dog],
      centroids: [cat],
      centroidSizes: [5],
      threshold: 0.9,
    );
    expect(res[0].createdNew, isFalse);
    expect(res[0].clusterIdx, 0);
    expect(res[1].createdNew, isTrue);
    expect(res[1].clusterIdx, 1);
  });

  test('连续新照片成同一新簇', () {
    final cat = _v([1, 0, 0]);
    final dog1 = _v([0, 1, 0]);
    final dog2 = _v([0, 0.98, 0.02]);
    final res = assignIncremental(
      photoIds: ['d1', 'd2'],
      vectors: [dog1, dog2],
      centroids: [cat],
      centroidSizes: [3],
      threshold: 0.9,
    );
    expect(res[0].createdNew, isTrue);
    expect(res[1].createdNew, isFalse);
    expect(res[1].clusterIdx, res[0].clusterIdx);
  });

  group('会话内二次机会（S1b）', () {
    // 角度 θ 的单位向量
    Float32List ang(double theta) => _v([math.cos(theta), math.sin(theta)]);

    test('同会话 cos 0.45 并入既有簇；不传参数则新建', () {
      final c = ang(0);
      final p = ang(math.acos(0.45));
      final base = assignIncremental(
        photoIds: ['p'], vectors: [p], centroids: [c], centroidSizes: [4],
        threshold: 0.80,
      );
      expect(base[0].createdNew, isTrue);
      final unitSess = [<int>{7}];
      final res = assignIncremental(
        photoIds: ['p'], vectors: [p], centroids: [c], centroidSizes: [4],
        threshold: 0.80,
        photoSessionIds: [7], centroidSessionIds: unitSess, sessionThreshold: 0.40,
      );
      expect(res[0].createdNew, isFalse);
      expect(res[0].clusterIdx, 0);
      expect(unitSess[0], contains(7)); // 会话集不回写重复
    });

    test('异会话 cos 0.45 不并入（会话门拦住）', () {
      final c = ang(0);
      final p = ang(math.acos(0.45));
      final res = assignIncremental(
        photoIds: ['p'], vectors: [p], centroids: [c], centroidSizes: [4],
        threshold: 0.80,
        photoSessionIds: [9], centroidSessionIds: [<int>{7}], sessionThreshold: 0.40,
      );
      expect(res[0].createdNew, isTrue);
    });

    test('强合并（0.85）跨会话照常并入', () {
      final c = ang(0);
      final p = ang(math.acos(0.85));
      final res = assignIncremental(
        photoIds: ['p'], vectors: [p], centroids: [c], centroidSizes: [4],
        threshold: 0.80,
        photoSessionIds: [9], centroidSessionIds: [<int>{7}], sessionThreshold: 0.40,
      );
      expect(res[0].createdNew, isFalse);
    });

    test('新簇的会话集收录照片会话 id（同批后续照片可二次机会并入）', () {
      final d1 = ang(1.0);
      final d2 = ang(1.0 + math.acos(0.45));
      final unitSess = <Set<int>>[<int>{}]; // 既有簇无会话
      final res = assignIncremental(
        photoIds: ['d1', 'd2'], vectors: [d1, d2],
        centroids: [ang(0)], centroidSizes: [4],
        threshold: 0.80,
        photoSessionIds: [7, 7], centroidSessionIds: unitSess, sessionThreshold: 0.40,
      );
      expect(res[0].createdNew, isTrue);
      expect(res[1].createdNew, isFalse);
      expect(res[1].clusterIdx, res[0].clusterIdx);
      expect(unitSess.last, contains(7));
    });

    test('不传会话参数行为与旧版一致（cos 0.45 建新簇）', () {
      final c = ang(0);
      final p = ang(math.acos(0.45));
      final res = assignIncremental(
        photoIds: ['p'], vectors: [p], centroids: [c], centroidSizes: [4],
        threshold: 0.80,
      );
      expect(res[0].createdNew, isTrue);
    });
  });

  group('B3-T8 跨模型指纹门（纯函数，合成夹具）', () {
    const exp = {
      'd': 'text-model|d|768',
      's': 'vision-model|s|1024',
      'c': 'vision-model|c|1152',
    };

    test('三域非空指纹均与期望一致 → allow（含维度 768/1024/1152）', () {
      expect(
        resolveFingerprintGate({'d0001': exp['d']!, 's0001': exp['s']!, 'c0001': exp['c']!}, exp).allow,
        isTrue,
      );
    });

    test('d/s/c 任一域非空错指纹都触发 mismatch（三域参数化）', () {
      for (final prefix in const ['d', 's', 'c']) {
        final loaded = {
          for (final p in const ['d', 's', 'c'])
            '${p}0001': p == prefix ? 'other-model|$p|999' : exp[p]!,
        };
        expect(
          resolveFingerprintGate(loaded, exp).allow,
          isFalse,
          reason: 'prefix=$prefix 非空错指纹必须 mismatch',
        );
      }
    });

    test('空串旧行不误挡（ABSENCE 由顺序门先写实）', () {
      expect(
        resolveFingerprintGate({'d0001': '', 's0001': exp['s']!, 'c0001': ''}, exp).allow,
        isTrue,
      );
    });
  });
}
