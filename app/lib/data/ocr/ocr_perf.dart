/// OCR 设备自适应（2026-09-11）：自动基准测试 + SharedPreferences 持久化。
///
/// 背景：并发最优配置因机而异（A53 小核机 2 实例最优、4 实例撞内存墙反慢
/// 2.5x；大核旗舰可能 3-4 更好）。首扫前用样本图对 1/2/3 实例各测一轮，
/// 取吞吐最高档持久化；设置页可手动覆盖 + 重测。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'paddle_ocr_native_service.dart';

class OcrPerf {
  static const _kPool = 'ocr_perf_pool';
  static const _kThreads = 'ocr_perf_threads';
  static const _kTested = 'ocr_perf_tested';

  /// 已持久化的配置（未测过返回 null → 调用方用默认 2×2）。
  static Future<({int pool, int threads})?> load() async {
    final sp = await SharedPreferences.getInstance();
    if (sp.getBool(_kTested) ?? false) {
      final p = sp.getInt(_kPool);
      final t = sp.getInt(_kThreads);
      if (p != null && t != null) return (pool: p, threads: t);
    }
    return null;
  }

  /// 手动档写入（设置页）。
  static Future<void> saveManual(int pool, int threads) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setInt(_kPool, pool);
    await sp.setInt(_kThreads, threads);
    await sp.setBool(_kTested, true); // 手动档也算已配置
  }

  /// 自动基准测试：对 poolSizes 每档建池 → 样本图并发测吞吐 → 取最快。
  /// 样本分层采样（2026-09-11）：大/中/小图各取 2 张——全小图会测出虚高
  /// 并发档、全大图虚低；分层后档位选择对全量分布稳健。
  static Future<({int pool, int threads, double msPerImg})> autotune(
    List<File> samples, {
    List<int> poolSizes = const [1, 2, 3],
  }) async {
    ({int pool, int threads, double msPerImg})? best;
    for (final n in poolSizes) {
      if (n > Platform.numberOfProcessors) break; // 不超逻辑核
      final svc = PaddleOcrNativeService(poolSize: n, threadsPerEngine: 2);
      try {
        final sw = Stopwatch()..start();
        var done = 0;
        for (var i = 0; i < samples.length; i += n) {
          final end = (i + n).clamp(0, samples.length);
          final batch = samples.sublist(i, end);
          await Future.wait([
            // 只计真正成功的识别（R3：recognize 恒返回不抛，缺模型时全
            // failed——若计入 done 会测出 ~0ms/img 假档位并落档钉死）。
            for (final f in batch)
              svc.recognize(f, width: 768, height: 768).then(
                  (r) => r.status == 'done' ? done++ : null),
          ]);
        }
        sw.stop();
        final ms = done > 0 ? sw.elapsedMilliseconds / done : 1e9;
        debugPrint('[album-ocrperf] pool=$n -> ${ms.toStringAsFixed(0)}ms/img');
        // 零成功档位不参与选优（无信号）。
        if (done > 0 && (best == null || ms < best.msPerImg)) {
          best = (pool: n, threads: 2, msPerImg: ms);
        }
      } catch (e) {
        debugPrint('[album-ocrperf] pool=$n failed: $e');
      } finally {
        svc.close();
        // 档位切换缓冲：dispose 在插件 worker 队列异步执行，
        // 立即建下一档引擎会有 N+M 引擎同时驻留的内存尖峰。
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    }
    // 零成功=无信号（如缺模型全 failed，unbundle 后可达的新态）：保持
    // 默认 2×2 且跳过持久化——落档会把假档位永久钉死、供料后也不再自测。
    if (best == null) {
      debugPrint('[album-ocrperf] 各档零成功（无信号），保持默认 2×2 不落档');
      return (pool: 2, threads: 2, msPerImg: 0.0);
    }
    final r = best;
    final sp = await SharedPreferences.getInstance();
    await sp.setInt(_kPool, r.pool);
    await sp.setInt(_kThreads, r.threads);
    await sp.setBool(_kTested, true);
    debugPrint(
        '[album-ocrperf] autotune best=${r.pool}x${r.threads} (${r.msPerImg.toStringAsFixed(0)}ms/img)');
    return r;
  }
}