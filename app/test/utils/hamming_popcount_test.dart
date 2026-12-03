/// P2-POPCOUNT：`hammingDistance` 改 SWAR 位计数后的等价锁——
/// 随机 64 位（含符号位置 1）与逐位参照逐一相等、边界值、源码形态锁
/// （`>>>` 在位、旧 Kernighan 逐位清零循环 `x &= x - 1` 不得复辟）。
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/utils/math_ext.dart';

/// 逐位参照：对 64 个位置各取一位求和（测试内独立实现，不复用被测函数）。
int _referencePopcount(int v) {
  var c = 0;
  for (var bit = 0; bit < 64; bit++) {
    c += (v >>> bit) & 1;
  }
  return c;
}

void main() {
  test('随机 2000 对 64 位哈希：与逐位参照逐一相等', () {
    final rng = Random(20261201);
    var signBitSeen = 0;
    for (var k = 0; k < 2000; k++) {
      int next() {
        final hi = rng.nextInt(1 << 32);
        final lo = rng.nextInt(1 << 32);
        final v = (hi << 32) | lo;
        if (v < 0) signBitSeen++;
        return v;
      }

      final a = next();
      final b = next();
      expect(hammingDistance(a, b), _referencePopcount(a ^ b),
          reason: 'pair #$k');
    }
    // 种子下符号位自然置 1 的值必须真的出现过，否则本测试没覆盖算术右移陷阱。
    expect(signBitSeen, greaterThan(0));
  });

  test('边界值：零/全 1/符号位', () {
    expect(hammingDistance(0, 0), 0);
    expect(hammingDistance(0, -1), 64);
    expect(hammingDistance(-1, -1), 0);
    expect(hammingDistance(1 << 63, 0), 1);
    expect(hammingDistance(1 << 63, -1), 63);
    expect(hammingDistance(0x5555555555555555, 0x5555555555555555 ^ -1), 64);
  });

  test('源码锁：hammingDistance 用无符号右移 >>>，不含逐位清零循环', () {
    final src = File('lib/core/utils/math_ext.dart').readAsStringSync();
    final start = src.indexOf('int hammingDistance(');
    expect(start, greaterThanOrEqualTo(0), reason: '函数声明须在文件内');
    // 函数体切片钳到文件末尾：文件短于 400 字符时不越界，红要红在断言上。
    final end = start + 400 < src.length ? start + 400 : src.length;
    final body = src.substring(start, end);
    expect(body, contains('>>>'));
    expect(src, isNot(contains('x &= x - 1')));
  });
}
