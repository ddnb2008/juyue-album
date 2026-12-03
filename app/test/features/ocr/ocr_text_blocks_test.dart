/// OCR 文本块规划单测（P0 build_ocr_vec 口径）。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/ocr/ocr_text_blocks.dart';

void main() {
  test('短文本单块', () {
    final b = planBlocks(
        photoId: 'p1', text: '你好世界', dirName: 'Camera', fileName: 'IMG_1');
    expect(b.length, 1);
    expect(b.first.blockId, matches(RegExp(r'^p1#b0#[0-9a-f]{8}$')));
    expect(b.first.text, '你好世界');
  });

  test('长文本切 500 字块且 ≤8 块', () {
    final t = List.filled(3600, '字').join();
    final b = planBlocks(
        photoId: 'p2', text: t, dirName: 'Camera', fileName: 'IMG_2');
    expect(b.length, 8); // ceil(3600/500)=8
    for (final x in b) {
      expect(x.text.length, lessThanOrEqualTo(500));
    }
  });

  test('CJK 目录名追加文件名块', () {
    final b = planBlocks(
        photoId: 'p3', text: 'x', dirName: 'CamScanner', fileName: '扫描全能王-1');
    expect(
        b.any((x) => RegExp(r'^p3#name#[0-9a-f]{8}$').hasMatch(x.blockId)),
        isTrue);
  });

  test('非 CJK 且无 OCR 文本 → 空', () {
    final b = planBlocks(
        photoId: 'p4', text: '  ', dirName: 'Camera', fileName: 'IMG_4');
    expect(b, isEmpty);
  });

  test('空白折叠', () {
    final b = planBlocks(
        photoId: 'p5', text: 'a   b\n\nc', dirName: 'Camera', fileName: 'IMG_5');
    expect(b.first.text, 'a b c');
  });

  // T23（2026-11-10）：blockId 拼入块文本内容 hash 的四条锁定。

  test('同文本两次独立规划 blockId 完全一致（稳定性锁）', () {
    final a = planBlocks(
        photoId: 'p9',
        text: '发票抬头甲公司 税号 12345 合计 678 元',
        dirName: 'CamScanner',
        fileName: '扫描件-9');
    final b = planBlocks(
        photoId: 'p9',
        text: '发票抬头甲公司 税号 12345 合计 678 元',
        dirName: 'CamScanner',
        fileName: '扫描件-9');
    expect(b.map((x) => x.blockId).toList(), a.map((x) => x.blockId).toList());
    // hash 段确实存在（防退化回纯序号 id）
    expect(a.every((x) => RegExp(r'#[0-9a-f]{8}$').hasMatch(x.blockId)), isTrue);
  });

  test('文本变化 → 至少一个 blockId 变化（修复本体）', () {
    final old = planBlocks(
        photoId: 'p10', text: '订单号 12345', dirName: 'Camera', fileName: 'IMG_10');
    final neu = planBlocks(
        photoId: 'p10', text: '订单号 67890', dirName: 'Camera', fileName: 'IMG_10');
    expect(neu.length, old.length);
    expect(
        neu.map((x) => x.blockId).toList(),
        isNot(equals(old.map((x) => x.blockId).toList())));
  });

  test('文本不变仅文件名变 → name 块 id 变、正文块 id 不变', () {
    final old = planBlocks(
        photoId: 'p11',
        text: '合同编号 2024-001 双方签章齐全',
        dirName: 'Scan',
        fileName: '合同-A');
    final neu = planBlocks(
        photoId: 'p11',
        text: '合同编号 2024-001 双方签章齐全',
        dirName: 'Scan',
        fileName: '合同-B');
    final oldBody =
        old.where((x) => !x.blockId.contains('#name#')).map((x) => x.blockId);
    final neuBody =
        neu.where((x) => !x.blockId.contains('#name#')).map((x) => x.blockId);
    expect(neuBody, equals(oldBody));
    expect(
        neu.where((x) => x.blockId.contains('#name#')).map((x) => x.blockId),
        isNot(equals(
            old.where((x) => x.blockId.contains('#name#')).map((x) => x.blockId))));
  });

  test('块数/顺序/文本载荷对固定输入保持不变（保护 500 字切分与 8 块上限）', () {
    final t = List.generate(3600, (i) => '段$i').join(' ');
    final b = planBlocks(
        photoId: 'p12', text: t, dirName: 'Camera', fileName: '扫描件-12');
    // 8 块上限（正文）+ name 块垫底 = 9；每块 ≤500 字 + 顺序为 b0..b7
    expect(b.length, 9);
    for (var i = 0; i < 8; i++) {
      expect(b[i].blockId, startsWith('p12#b$i#'));
      expect(b[i].text.length, lessThanOrEqualTo(500));
    }
    // name 块垫底（既有序：正文块在前，name 块在后）
    expect(b.last.blockId, contains('#name#'));
    // 同输入重规划：计数/顺序/载荷逐位一致
    final again = planBlocks(
        photoId: 'p12', text: t, dirName: 'Camera', fileName: '扫描件-12');
    expect(again.length, b.length);
    for (var i = 0; i < b.length; i++) {
      expect(again[i].text, b[i].text);
      expect(again[i].blockId, b[i].blockId);
    }
  });
}
