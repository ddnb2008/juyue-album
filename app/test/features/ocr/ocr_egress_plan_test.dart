/// 安全批次 2 S9（m4）：本地档 OCR 恒离线——出网计划纯函数 + 源码锁。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/ocr/ocr_mode.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/ocr/ocr_controller.dart';

void main() {
  test('m4 resolveOcrPlan：云端档按偏好', () {
    final r = resolveOcrPlan(ActiveMode.cloud, OcrMode.online, true);
    expect(r.mode, OcrMode.online);
    expect(r.cloudRetry, isTrue);
    final r2 = resolveOcrPlan(ActiveMode.cloud, OcrMode.offline, false);
    expect(r2.mode, OcrMode.offline);
    expect(r2.cloudRetry, isFalse);
  });

  test('m4 resolveOcrPlan：本地档恒离线且疑难池关', () {
    final r = resolveOcrPlan(ActiveMode.local, OcrMode.online, true);
    expect(r.mode, OcrMode.offline);
    expect(r.cloudRetry, isFalse);
  });

  test('m4 源码锁：start() 经 resolveOcrPlan 取计划', () {
    final src = File('lib/features/ocr/ocr_controller.dart').readAsStringSync();
    expect(src, contains('resolveOcrPlan('));
    expect(src, isNot(contains('final ocrMode = await OcrModeStore.load();')));
    expect(src, contains('final cloudEnabled = plan.cloudRetry;'));
  });
}
