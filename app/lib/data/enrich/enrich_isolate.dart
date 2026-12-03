/// Enrich parse-only isolate offload (2026-11-15 混合方案).
///
/// 设计契约：HTTP 留主 isolate（共享连接池 EnrichClient._http，连接复用），
/// 仅 parse 下放 per-parse Isolate.run。
///
/// 为什么（实测数据）：
/// - parse（jsonDecode ~20KB + 2176 次 .toDouble()：1024-dim ocr_vec + 1152-dim visual_vec）
///   是同步 CPU 大头，致 UI 卡顿
/// - 旧全下放方案（commit 9c634c2：HTTP+parse 全进 Isolate.run + per-call HttpClient）
///   实测 +21-53% 进程 CPU + 连接 churn 打挂模拟器网络
/// - 混合方案：连接复用回归（HTTP 主 isolate 共享池）+ parse 离 UI 线程（Isolate.run）
///
/// 测试绕过：FLUTTER_TEST 环境变量 && !forceIsolate → 直接调 parseEnrichResponse（主 isolate）
/// 生产或 forceIsolate=true → Isolate.run 包 parse
library;

import 'dart:io';
import 'dart:isolate';

import 'enrich_client.dart';

/// Parse-only isolate offload.
///
/// [forceIsolate]=true 强制走 Isolate.run（即使测试环境）。
/// 测试环境（FLUTTER_TEST 环境变量存在）且 !forceIsolate → 直接调 parseEnrichResponse
/// （test framework 的 mock server 不跨 isolate 边界，但 parse 是纯函数无 I/O，直接调安全）。
Future<EnrichResult> parseEnrichResponseIsolated(
  String jsonStr, {
  bool forceIsolate = false,
}) async {
  final isTest = Platform.environment.containsKey('FLUTTER_TEST');
  
  if (isTest && !forceIsolate) {
    // 测试模式：直接 parse（无 isolate 包装）
    return EnrichClient.parseEnrichResponse(jsonStr);
  }
  
  // 生产模式或 forceIsolate=true：走真 isolate
  return Isolate.run(() => EnrichClient.parseEnrichResponse(jsonStr));
}
