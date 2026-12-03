import 'package:flutter/foundation.dart';

/// 最近框架异常环形缓冲（E4/S12，2026-11-26）：给「复制管线诊断」用。
///
/// 每条只存异常类型名与栈前 [kFrameworkErrorFrames] 帧——永不存 message、
/// context、informationCollector（它们会带照片文件名、路径、OCR 原文）。
/// 类型名与首帧都等于最新一条的不重复存；进程内、最多 [kFrameworkErrorCap] 条。
const int kFrameworkErrorCap = 20;
const int kFrameworkErrorFrames = 5;

typedef FrameworkErrorEntry = ({String type, List<String> frames});

final _entries = <FrameworkErrorEntry>[];

/// 当前缓冲（旧→新）的只读副本。
List<FrameworkErrorEntry> get frameworkErrors => List.unmodifiable(_entries);

/// 栈前 [kFrameworkErrorFrames] 个非空帧（diagnostics 与 release 转发共用）。
List<String> _framesOf(StackTrace stack) => stack
    .toString()
    .split('\n')
    .where((l) => l.trim().isNotEmpty)
    .take(kFrameworkErrorFrames)
    .toList();

/// 公共帧 helper：未捕获异步错误与 release 日志共用，最多 5 帧非空。
List<String> frameworkErrorFramesFor(StackTrace stack) => _framesOf(stack);

List<String> _errorFrames(FlutterErrorDetails details) =>
    _framesOf(details.stack ?? StackTrace.empty);

/// release 转发给默认 handler 的栈：只有上面那几帧，无消息/上下文。
StackTrace frameworkErrorTrace(FlutterErrorDetails details) =>
    StackTrace.fromString(_errorFrames(details).join('\n'));

/// 记一条：FlutterError.onError 的首句调用，debug 与 release 都走。
void recordFrameworkError(FlutterErrorDetails details) {
  final frames = _errorFrames(details);
  final entry = (
    type: details.exception.runtimeType.toString(),
    frames: frames,
  );
  if (_entries.isNotEmpty &&
      _entries.last.type == entry.type &&
      _first(_entries.last.frames) == _first(frames)) {
    return;
  }
  if (_entries.length >= kFrameworkErrorCap) _entries.removeAt(0);
  _entries.add(entry);
}

String _first(List<String> frames) => frames.isEmpty ? '' : frames.first;

/// 未捕获异步错误（PlatformDispatcher.onError）：与框架异常同形状入缓冲，
/// 只存类型名+前五帧，error.toString() 永不入内。
void recordUncaughtError(Object error, StackTrace stack) {
  final entry = (
    type: error.runtimeType.toString(),
    frames: frameworkErrorFramesFor(stack),
  );
  if (_entries.isNotEmpty &&
      _entries.last.type == entry.type &&
      _first(_entries.last.frames) == _first(entry.frames)) {
    return;
  }
  if (_entries.length >= kFrameworkErrorCap) _entries.removeAt(0);
  _entries.add(entry);
}

/// 「最近框架异常」一节的文本；缓冲为空=空串（诊断里不出这一节）。
String formatFrameworkErrors() {
  if (_entries.isEmpty) return '';
  final buf = StringBuffer()..writeln('最近框架异常：');
  for (var i = 0; i < _entries.length; i++) {
    buf.writeln('${i + 1}. ${_entries[i].type}');
    for (final f in _entries[i].frames) {
      buf.writeln('   ${f.trim()}');
    }
  }
  return buf.toString();
}

@visibleForTesting
void clearFrameworkErrors() => _entries.clear();
