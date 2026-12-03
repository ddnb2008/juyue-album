/// 调试命令两层映射源级锁（E2 / 架构审查 F-14，2026-11-26）。
///
/// `adb shell am start ... --es debug_cmd <词>` 走两层各管一半的映射：
/// MainActivity.kt `when (cmd)` 把词翻译成 MethodChannel 方法名，lib/main.dart
/// 的 `switch (call.method)` 再按方法名分派。任一层漏接=静默落 else。此前
/// else 兜底触发 debugScan（全库重扫）——未知命令（手误）等于偷偷起一轮
/// 全量扫描；现在 else 只打一行警告、不派发。`scan` 此前仅靠兜底才「能用」，
/// 现为显式分支。仓库既有 idiom = fixb_wiring_source_lock_test.dart。
/// E8（2026-11-26）：else 清空三个待派发字段并 return，公共尾的「已派发」行
/// 对未知命令不可达。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _kotlinPath =
    'android/app/src/main/kotlin/com/ddnb2008/juyue/MainActivity.kt';
const _dartPath = 'lib/main.dart';

/// Kotlin `when (cmd)` 块正文（到 8 空格缩进的块收尾）。
String _kotlinWhenBlock(String src) {
  final start = src.indexOf('when (cmd) {');
  expect(start, greaterThanOrEqualTo(0), reason: 'MainActivity.kt 须有 when (cmd) 分发块');
  return src.substring(start, src.indexOf('\n        }', start));
}

/// Kotlin `when (cmd)`：每个键 → 该分支首个 invokeMethod 的方法名。
Map<String, String> _kotlinWhenMapping(String src) {
  final block = _kotlinWhenBlock(src);
  final keys = RegExp(r'"([A-Za-z0-9]+)"\s*->').allMatches(block).toList();
  expect(keys, isNotEmpty);
  final out = <String, String>{};
  for (var i = 0; i < keys.length; i++) {
    final body = block.substring(
        keys[i].end, i + 1 < keys.length ? keys[i + 1].start : block.length);
    final m = RegExp(r'invokeMethod\("([A-Za-z0-9]+)"').firstMatch(body);
    expect(m, isNotNull, reason: '分支 ${keys[i].group(1)} 未派发任何方法');
    out[keys[i].group(1)!] = m!.group(1)!;
  }
  return out;
}

/// Dart `switch (call.method)` 的 case 标签全集（到函数收尾）。
Set<String> _dartCaseLabels(String src) {
  final start = src.indexOf('switch (call.method) {');
  expect(start, greaterThanOrEqualTo(0), reason: 'main.dart 须有调试通道 switch');
  final body = src.substring(start, src.indexOf('\n}\n', start));
  return RegExp(r"case '([A-Za-z0-9]+)':")
      .allMatches(body)
      .map((m) => m.group(1)!)
      .toSet();
}

void main() {
  late String kt;
  late String dartSrc;

  setUp(() {
    kt = File(_kotlinPath).readAsStringSync();
    dartSrc = File(_dartPath).readAsStringSync();
  });

  test('两层映射集合相等：Kotlin when 键经 invokeMethod 方法名 = Dart case 标签', () {
    final mapped = _kotlinWhenMapping(kt).values.toSet();
    final labels = _dartCaseLabels(dartSrc);
    expect(mapped.difference(labels), isEmpty,
        reason: 'Kotlin 派发了 Dart 不认的方法名');
    expect(labels.difference(mapped), isEmpty,
        reason: 'Dart case 在 Kotlin 层没有入口词');
  });

  test('Kotlin else 分支只告警不派发（未知命令不再落全库重扫）', () {
    final block = _kotlinWhenBlock(kt);
    final elseAt = block.indexOf('else ->');
    expect(elseAt, greaterThanOrEqualTo(0), reason: 'when (cmd) 须有 else 分支');
    final elseBody = block.substring(elseAt);
    expect(elseBody.contains('invokeMethod'), isFalse,
        reason: 'else 不得派发任何方法（此前兜底 debugScan=偷偷全库重扫）');
    expect(elseBody.contains('unknown debug_cmd: '), isTrue,
        reason: '未知命令须在 logcat 留下 unknown debug_cmd 警告行');
  });

  test('scan 是显式分支并映射到 debugScan（不再依赖兜底）', () {
    expect(_kotlinWhenMapping(kt), containsPair('scan', 'debugScan'));
  });

  test('Kotlin else 分支清空待派发字段并 return：未知命令不落「已派发」行', () {
    final block = _kotlinWhenBlock(kt);
    final elseAt = block.indexOf('else ->');
    expect(elseAt, greaterThanOrEqualTo(0), reason: 'when (cmd) 须有 else 分支');
    final elseBody = block.substring(elseAt);
    final returnAt = elseBody.indexOf('return');
    expect(returnAt, greaterThanOrEqualTo(0),
        reason: 'else 须在公共尾之前 return（此前告警之后仍打印已派发行）');
    final beforeReturn = elseBody.substring(0, returnAt);
    for (final field in ['pendingCmd', 'pendingKey', 'pendingQuery']) {
      expect(beforeReturn.contains('$field = null'), isTrue,
          reason: 'else 须与公共尾一样在 return 前清空 $field');
    }
    expect(elseBody.contains('dispatched via launch intent'), isFalse,
        reason: '「已派发」行须留在 when 之后，else 已 return 故对未知命令不可达');
  });
}
