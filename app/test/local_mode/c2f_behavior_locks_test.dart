// 只锁工作树里确实改了的可观察行为；#60（原生 release 门）无法在 Dart
// 测试里驱动，#125/#223/#251/#250/#330/#403 为 DEFERRED/NOTFOUND 或
// 纯静态结构/既有测试已覆盖，不造空转测试。
library;

import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/config/api_keys.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/main.dart';

void main() {
  group('#126 启动失败页粘住', () {
    FlutterErrorDetails details() => FlutterErrorDetails(
        exception: StateError('c2f probe'), library: 'c2f_behavior_locks_test');

    test('启动窗口已关但曾失败：仍返回启动失败页', () {
      final w = buildErrorWidget(details(),
          startupComplete: true, startupFailed: true);
      expect(w, isA<StartupFailureApp>(),
          reason: '窗口内失败过就不能降级成静默灰块');
    });

    test('窗口已关且从未失败：默认参数保持旧行为', () {
      final w = buildErrorWidget(details(), startupComplete: true);
      expect(w, isNot(isA<StartupFailureApp>()));
    });
  });

  group('#150 键写入落盘后才返回', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('save(set) 返回后 load 立即可见；save(clear) 返回后键已消失', () async {
      await ApiKeysStore.save(judge: 'c2f-probe-key');
      expect((await ApiKeysStore.load())['judge'], 'c2f-probe-key',
          reason: '未 await 的写入会让「已保存」先于落盘');
      await ApiKeysStore.save(judge: '');
      expect((await ApiKeysStore.load())['judge'], isEmpty,
          reason: 'remove 同样要等落盘，否则「已清除」是假回执');
    });
  });

  group('#401 注入 key 用一次即清', () {
    test('OcrVecController：第二轮 start 不复用上一轮注入的 key', () async {
      // 空库 + 空 key：注入的 key 只够让第一轮越过 error 门。
      // 若 key 未被清掉，第二轮同样越过 error 门走到 done。
      final dir = Directory.systemTemp.createTempSync('c2f-ocrvec');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = AppDatabase.openAt(File('${dir.path}/album.db'));
      addTearDown(db.close);
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      addTearDown(container.dispose);
      final ctrl = container.read(ocrVecControllerProvider.notifier);
      ctrl.setApiKey('c2f-probe-key');
      await ctrl.start();
      expect(ctrl.state.phase, isNot(OcrVecPhase.error),
          reason: '第一轮应取到注入 key');
      // 第一轮必然因空文本表不发起网络请求而 done；没有 key 时第二轮直接 error。
      await ctrl.start();
      expect(ctrl.state.phase, OcrVecPhase.error,
          reason: '注入 key 不得变成进程级凭证覆盖');
    });
  });
}
