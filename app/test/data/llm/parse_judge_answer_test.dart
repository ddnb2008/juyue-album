// juyue_album/test/data/llm/parse_judge_answer_test.dart
/// 判官回答解析测试（2026-09-20 真机课程表回归）：标准格式 + 变体
/// 「否(序号列表)」取反——3.5/3.7 都会答「否(1, 3, 4, 5)」实为第 2 张
/// 命中，按「是」开头硬解析会把命中窗整窗错杀。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';

void main() {
  test('是(序号列表)：命中序号', () {
    final v = parseJudgeAnswer('是 (1, 3)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, [1, 3]);
  });

  test('是：无序号 → yes 空命中（语义上等同否）', () {
    final v = parseJudgeAnswer('是', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, isEmpty);
  });

  test('否(1, 3, 4, 5)：取反 → 命中 2（真机课程表案例）', () {
    final v = parseJudgeAnswer('否(1, 3, 4, 5)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, [2]);
  });

  test('否(全序号)：取反空集 → yes 空命中', () {
    final v = parseJudgeAnswer('否(1, 2, 3, 4, 5)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, isEmpty);
  });

  test('否：纯否一个字 → no', () {
    expect(parseJudgeAnswer('否', 5).answer, 'no');
  });

  test('yes 前缀兼容（英文变体）', () {
    final v = parseJudgeAnswer('Yes (1, 2)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, [1, 2]);
  });

  test('是(：中缀括号兼容 + 超界序号滤除', () {
    final v = parseJudgeAnswer('命中，是(2, 7)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, [2]);
  });

  test('否(7)：序号全超界 → 取反全集命中', () {
    final v = parseJudgeAnswer('否(7)', 5);
    expect(v.answer, 'yes');
    expect(v.hitIndexes, [1, 2, 3, 4, 5]);
  });
}
