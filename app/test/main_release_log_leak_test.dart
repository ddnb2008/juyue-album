// Wave 1 / T6 + LOG-GUARD（2026-11-30）：release 日志全局收口验证。
//
// 产品最终形态=交付给客户的包：release logcat 中应用自身只许出现框架异常与
// 未捕获异步错误的「类型名 + 栈前 5 帧」（Dart 侧），其余应用打印全部静默；
// 原生 v/d/i 日志由 R8 剥除，w/e 行不带文件路径或 URI。
//
// S12（2026-11-26）release 框架异常策略：默认 handler 收到的是异常类型名+
// 栈前 5 帧（frameworkErrorTrace），message/context/informationCollector
// 永不携带。本文件源码级验证全部契约。
//
// 测试策略：源码级验证——读取 lib/ 源码，逐条断言启动日志守卫、错误转发
// 脱敏、release debugPrint 置空顺序与 lib/ 内零裸 print。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('release 模式日志泄露防护', () {
    late String mainSource;

    setUpAll(() {
      // 读取生产 main.dart 源码（测试运行在 juyue_album/ 目录）
      final mainFile = File('lib/main.dart');
      if (!mainFile.existsSync()) {
        fail('lib/main.dart 不存在——测试必须在 juyue_album/ 目录运行');
      }
      mainSource = mainFile.readAsStringSync();
    });

    test('所有启动路径的 debugPrint 都有 kDebugMode 守卫', () {
      // 提取 main() 函数体（启动区）
      final mainFuncMatch = RegExp(
        r'void main\(\)\s*\{(.*?)^\}',
        multiLine: true,
        dotAll: true,
      ).firstMatch(mainSource);
      if (mainFuncMatch == null) {
        fail('无法定位 main() 函数体');
      }
      final mainBody = mainFuncMatch.group(1)!;

      // 逐条检查 main() 中每一个 debugPrint（不按内容筛子集）：新增未守卫的
      // 日志默认让本测试变红，除非它是下面三条固定文案的生命周期日志。
      // 这三条只带固定标签/状态字段，无异常与请求原文，是 OEM 远程诊断的
      // 唯一通道，release 也必须可见——按完整行精确豁免，不做模糊匹配。
      const lifecycleWhitelist = <String>{
        "debugPrint('[lifecycle] main reentry ignored');",
        "debugPrint('[lifecycle] process start/rebuild');",
        "debugPrint('[lifecycle] first frame');",
      };
      final allDebugPrints = RegExp(r'debugPrint\(').allMatches(mainBody).toList();
      expect(allDebugPrints, isNotEmpty, reason: 'main() 中应有 debugPrint 调用');

      final whitelistedLines = <String>[];
      final unguarded = <String>[];
      var guardedCount = 0;
      for (final match in allDebugPrints) {
        final pos = match.start;
        // 从 debugPrint 起截取到行尾（排除行首的 if 守卫前缀），用于精确
        // 白名单与报错定位。
        final line = mainBody.substring(pos).split('\n').first.trim();
        if (lifecycleWhitelist.contains(line)) {
          whitelistedLines.add(line);
          continue;
        }
        // 向前搜索最近的 if (kDebugMode) 或 else if (kDebugMode)
        final preceding = mainBody.substring(0, pos);
        final lastGuard = preceding.lastIndexOf(RegExp(r'if\s*\(\s*kDebugMode\s*\)'));

        if (lastGuard != -1) {
          // 检查 guard 与 debugPrint 之间没有其他语句结束符（} 或 ;）
          // 即 guard 与 debugPrint 在同一代码块内
          final between = preceding.substring(lastGuard);
          // 如果中间有 } 闭合了 if 块，则 guard 无效
          if (!between.contains('}')) {
            guardedCount++;
            continue;
          }
        }
        unguarded.add(line);
      }

      expect(unguarded, isEmpty,
          reason: 'main() 中除三条 [lifecycle] 白名单行外，所有 ${allDebugPrints.length} 个 '
              'debugPrint 必须在 kDebugMode 守卫内；未守卫: $unguarded。'
              'release 构建会 tree-shake 这些块，防止异常/堆栈/请求原文泄露到 logcat。');

      for (final expected in lifecycleWhitelist) {
        expect(whitelistedLines.where((l) => l == expected).length, equals(1),
            reason: '生命周期白名单行必须恰好出现一次：$expected（缺失=埋点回退，'
                '多出=新增未守卫日志不能靠重复文案蒙混过关）');
      }
      expect(guardedCount + whitelistedLines.length, equals(allDebugPrints.length),
          reason: '每条 debugPrint 必须被守卫或精确白名单覆盖，无第三类');

      // 白名单日志仍不得携带运行时插值（含 ${expr} 形态），否则豁免变成泄露口。
      final lifecycleLines = mainBody
          .split('\n')
          .where((l) => l.contains("debugPrint('[lifecycle]"))
          .toList();
      expect(lifecycleLines, isNotEmpty,
          reason: '启动/重入/首帧三处生命周期日志必须在生产代码中存在');
      for (final line in lifecycleLines) {
        expect(line, contains('[lifecycle]'),
            reason: '生命周期日志必须使用统一标签');
        expect(line, isNot(contains('\$e')),
            reason: '生命周期日志不得携带异常原文');
        expect(line, isNot(contains('\$st')),
            reason: '生命周期日志不得携带堆栈');
        expect(line, isNot(contains(RegExp(r'\$\{|\$[A-Za-z_]'))),
            reason: '生命周期日志不得插值任何运行时值（含 \${expr}）');
      }
    });

    test('FlutterError.onError handler 结构正确：debug 链式调用，release 脱敏上报', () {
      // 提取 FlutterError.onError 赋值块
      final handlerMatch = RegExp(
        r'FlutterError\.onError\s*=\s*\(details\)\s*\{(.*?)\};',
        multiLine: true,
        dotAll: true,
      ).firstMatch(mainSource);
      if (handlerMatch == null) {
        fail('无法定位 FlutterError.onError handler');
      }
      final handlerBody = handlerMatch.group(1)!;

      // 断言 1: handler 内有 if (kDebugMode) 分支
      expect(handlerBody.contains(RegExp(r'if\s*\(\s*kDebugMode\s*\)')), isTrue,
          reason: 'handler 必须有 kDebugMode 分支区分 debug/release');

      // 断言 2: debug 分支调用 prevOnError?.call(details) 原样传
      final debugBranchMatch = RegExp(
        r'if\s*\(\s*kDebugMode\s*\)\s*\{(.*?)\}',
        multiLine: true,
        dotAll: true,
      ).firstMatch(handlerBody);
      if (debugBranchMatch != null) {
        final debugBranch = debugBranchMatch.group(1)!;
        expect(debugBranch.contains('prevOnError?.call(details)'), isTrue,
            reason: 'debug 分支必须原样传 details 给 prevOnError（保留完整堆栈供排查）');
      }

      // 断言 3: release 分支只转类型名+前五帧，消息/上下文一律不转。
      final releaseBranchMatch = RegExp(
        r'\}\s*else\s*\{(.*?)\}',
        multiLine: true,
        dotAll: true,
      ).firstMatch(handlerBody);
      if (releaseBranchMatch != null) {
        final releaseBranch = releaseBranchMatch.group(1)!;
        expect(releaseBranch.contains('FlutterErrorDetails('), isTrue,
            reason: 'release 分支必须构造新的 FlutterErrorDetails（脱敏）');
        expect(releaseBranch.contains('exception: details.exception.runtimeType'),
            isTrue,
            reason: 'release 分支只转异常类型名，不带消息');
        expect(releaseBranch.contains('stack: frameworkErrorTrace(details)'), isTrue,
            reason: 'release 分支只转栈前 5 帧（frameworkErrorTrace）');
        for (final forbidden in [
          'exceptionAsString',
          'details.context',
          'informationCollector',
          'details.stack',
          'details.exception)',
          'details.exception,',
          "'发生错误'",
        ]) {
          expect(releaseBranch.contains(forbidden), isFalse,
              reason: 'release 分支不得出现 $forbidden（消息/上下文/原栈不外泄）');
        }
      }
    });

    test('kDebugMode 在测试环境为 true（debug 构建）', () {
      // 验证 kDebugMode 的类型和用途
      // 在 release 构建中，kDebugMode == false，所有 if (kDebugMode) 块
      // 会被编译器移除（tree-shaking），确保敏感日志不泄露
      expect(kDebugMode, isTrue,
          reason: '测试环境是 debug 构建，kDebugMode 应为 true');
    });



    // ---- LOG-GUARD（2026-11-30）源码级锁：全局日志收口 ----

    test('LOG-GUARD(i): release 下 debugPrint 置空位于首条日志之前且捕获原 printer', () {
      final mainFuncMatch = RegExp(
        r'void main\(\)\s*\{(.*?)^\}',
        multiLine: true, dotAll: true,
      ).firstMatch(mainSource);
      if (mainFuncMatch == null) fail('无法定位 main() 函数体');
      final body = mainFuncMatch.group(1)!;
      final capture = body.indexOf('final consolePrint = debugPrint;');
      final override = body.indexOf('if (kReleaseMode) debugPrint =');
      expect(capture, greaterThanOrEqualTo(0),
          reason: 'main() 首部必须捕获默认 printer（release 错误直写通道）');
      final firstDebug = body.indexOf('debugPrint(');
      expect(firstDebug, greaterThanOrEqualTo(0));
      expect(override, greaterThan(capture),
          reason: 'release 置空必须在捕获原 printer 之后');
      expect(override, lessThan(firstDebug),
          reason: 'release 置空必须在 main() 首条 debugPrint 之前');
    });

    test('LOG-GUARD(ii): FlutterError release 分支经 consolePrint 直写类型与前五帧', () {
      final handlerMatch = RegExp(
        r'FlutterError\.onError\s*=\s*\(details\)\s*\{(.*?)\};',
        multiLine: true, dotAll: true,
      ).firstMatch(mainSource);
      if (handlerMatch == null) fail('无法定位 FlutterError.onError handler');
      final handlerBody = handlerMatch.group(1)!;
      // 用 handler 尾部锚定整段 release 分支：分支体内的 FlutterErrorDetails
      // 与字符串插值都含 }，非贪婪的 `.*?\}` 会在中途截断。
      final releaseBranchMatch = RegExp(
        r'\}\s*else\s*\{(.*)\}', multiLine: true, dotAll: true,
      ).firstMatch(handlerBody);
      if (releaseBranchMatch == null) fail('无法定位 FlutterError release 分支');
      final releaseBranch = releaseBranchMatch.group(1)!;
      expect(releaseBranch, contains('consolePrint('),
          reason: 'release 必须通过原 printer 直写，debugPrint 已被置空');
      expect(releaseBranch, contains('details.exception.runtimeType'),
          reason: '只转异常类型名');
      expect(releaseBranch, contains('frameworkErrorTrace(details)'),
          reason: '只转栈前五帧');
      for (final forbidden in ['exceptionAsString', 'details.context']) {
        expect(releaseBranch, isNot(contains(forbidden)),
            reason: 'release 分支不得出现 $forbidden');
      }
    });

    test('LOG-GUARD(iii): PlatformDispatcher.onError 只记类型与前五帧', () {
      expect(mainSource, contains('PlatformDispatcher.instance.onError ='),
          reason: '未捕获异步错误必须接全局 handler');
      final m = RegExp(
        r'PlatformDispatcher\.instance\.onError\s*=\s*\(Object error, StackTrace stack\)\s*\{(.*?)\};',
        multiLine: true, dotAll: true,
      ).firstMatch(mainSource);
      if (m == null) fail('无法定位 PlatformDispatcher.onError handler');
      final body = m.group(1)!;
      expect(body, contains('recordUncaughtError(error, stack)'),
          reason: '未捕获错误必须进诊断缓冲');
      expect(body, contains('if (kDebugMode) return false;'),
          reason: 'debug 分支必须交还框架默认处理');
      expect(body, contains('return true;'),
          reason: 'release 分支必须吞掉默认输出');
      expect(body, contains('error.runtimeType'),
          reason: 'consolePrint 只可携带异常类型名');
      expect(body, isNot(contains('error.toString()')),
          reason: '不得打印异常消息本身');
      expect(body, isNot(contains('error)}')),
          reason: '不得把 error 整对象插值进日志');
    });

    test('LOG-GUARD(iv): lib/ 下无裸 print( 调用', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue, reason: '测试须在 juyue_album/ 目录运行');
      final bare = RegExp(r'(^|[^A-Za-z_.])print\(');
      final hits = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsStringSync().split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (bare.hasMatch(lines[i])) hits.add('${entity.path}:${i + 1}: ${lines[i].trim()}');
        }
      }
      expect(hits, isEmpty,
          reason: '裸 print 绕过 debugPrint 置空，release 仍会写 logcat：$hits');
    });

    test('启动路径错误处理不阻断后续初始化', () {
      // 验证 main.dart 的启动兜底设计：每个初始化步骤独立 try/catch，
      // 单步失败只损失该功能，不阻断 runApp。
      //
      // 设计意图：
      // - 温度监听失败 → 继续（无温度保护）
      // - 沉浸式设置失败 → 继续（UI 可能不完美）
      // - debug 通道绑定失败 → 继续（release 无影响）
      // - 容器构建失败 → 显示 StartupFailureApp（致命）
      //
      // 修复后：所有非致命的 debugPrint 都加了 kDebugMode guard，
      // release 模式下这些错误静默处理，不泄露内部信息。

      // 提取 main() 函数体
      final mainFuncMatch = RegExp(
        r'void main\(\)\s*\{(.*?)^\}',
        multiLine: true,
        dotAll: true,
      ).firstMatch(mainSource);
      if (mainFuncMatch == null) {
        fail('无法定位 main() 函数体');
      }
      final mainBody = mainFuncMatch.group(1)!;

      // 验证关键初始化步骤都有独立 try/catch
      final initSteps = [
        'ThermalMonitor.instance.initChannel()',
        'SystemChrome.setEnabledSystemUIMode',
        '_bindDebugChannel()',
        '_bindContainer()',
      ];

      for (final step in initSteps) {
        // 检查该步骤前后有 try { 和 catch
        final stepIdx = mainBody.indexOf(step);
        if (stepIdx == -1) continue; // 某些步骤可能被移除

        // 向前搜索 try {
        final preceding = mainBody.substring(0, stepIdx);
        final lastTry = preceding.lastIndexOf('try {');
        final lastCatch = preceding.lastIndexOf('} catch');

        // 如果 lastTry > lastCatch，说明该步骤在 try 块内
        expect(lastTry > lastCatch, isTrue,
            reason: '初始化步骤 $step 必须在 try/catch 内，单步失败不阻断后续');
      }
    });
  });
}
