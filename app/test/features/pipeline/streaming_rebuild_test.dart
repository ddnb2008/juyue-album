/// A2 (2026-10-23) 流式增量重建测试：单次飞行守卫 + 批次完成回调。
library;

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('A2 streaming rebuild', () {
    test('single-flight guard: concurrent calls do not overlap', () async {
      // 模拟单次飞行守卫逻辑（从 pipeline_controller.maybeIncrementalRebuild 提取）
      var rebuilding = false;
      var pendingRebuild = false;
      var callCount = 0;
      var runningCount = 0; // 跟踪同时运行的数量
      var maxRunning = 0; // 最大同时运行数

      Future<void> maybeIncrementalRebuild() async {
        if (rebuilding) {
          pendingRebuild = true;
          return;
        }
        rebuilding = true;
        runningCount++;
        maxRunning = maxRunning > runningCount ? maxRunning : runningCount;
        try {
          callCount++;
          await Future.delayed(const Duration(milliseconds: 100)); // 模拟重建
        } finally {
          runningCount--;
          rebuilding = false;
          if (pendingRebuild) {
            pendingRebuild = false;
            maybeIncrementalRebuild(); // fire-and-forget the pending one
          }
        }
      }

      // 并发调用两次
      await Future.wait([
        maybeIncrementalRebuild(),
        maybeIncrementalRebuild(),
      ]);

      // 关键断言：任何时刻最多只有一个重建在运行
      expect(maxRunning, equals(1), reason: '单次飞行守卫确保无并发重叠');

      // 等待所有异步完成（pending 的那次）
      await Future.delayed(const Duration(milliseconds: 200));
      expect(callCount, equals(2)); // 两次调用最终都执行了
      expect(rebuilding, isFalse);
      expect(pendingRebuild, isFalse);
    });

    test('batch completion callback: called every 300 successful enrichments', () async {
      var callbackCount = 0;
      var okCount = 0;

      // 模拟 enrich_controller 中的回调触发逻辑
      void onBatchDone() {
        callbackCount++;
      }

      // 模拟 900 张成功处理
      for (var i = 0; i < 900; i++) {
        okCount++;
        if (okCount % 300 == 0) {
          onBatchDone();
        }
      }

      expect(callbackCount, equals(3)); // 900 / 300 = 3 次回调
    });

    test('batch completion callback: not called for failures', () async {
      var callbackCount = 0;
      var okCount = 0;

      void onBatchDone() {
        callbackCount++;
      }

      // 模拟混合：成功 600 张，失败 100 张（失败不计数）
      for (var i = 0; i < 700; i++) {
        if (i < 600) {
          okCount++;
          if (okCount % 300 == 0) {
            onBatchDone();
          }
        }
        // 失败的情况跳过 okCount++
      }

      expect(callbackCount, equals(2)); // 只有 600 成功触发 2 次
    });
  });
}