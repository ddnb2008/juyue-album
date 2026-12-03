/// E4/S12（2026-11-26）：管线诊断附带最近框架异常——只含类型名与栈前 5 帧，
/// 永不含 message/context（照片文件名、路径不外泄）；上限 20；连续同条去重；
/// main.dart 的 FlutterError.onError 首句记录（debug/release 都走）。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/utils/framework_error_log.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';

FlutterErrorDetails _details(Object exception, String stack, {String? path}) =>
    FlutterErrorDetails(
      exception: exception,
      stack: StackTrace.fromString(stack),
      context: path == null ? null : DiagnosticsProperty<String>('path', path),
    );

String _frames(int n) => [
      for (var i = 0; i < n; i++)
        '#$i      build$i (package:juyue_album/ui/widgets/w$i.dart:${i + 1}:$i)'
    ].join('\n');

String _export() =>
    formatPipelineDiagnostics(photos: 0, clusters: 0, events: 0, mode: '暂无');

void main() {
  setUp(clearFrameworkErrors);

  test('导出不含异常消息与 context：照片文件名、路径都不外泄', () {
    recordFrameworkError(_details(
      StateError('Bad state: IMG_20240101_123456.jpg 解码失败'),
      '#0      decode (package:juyue_album/data/media/decoder.dart:12:9)',
      path: '/storage/emulated/0/DCIM/Camera/secret.jpg',
    ));
    final out = _export();
    expect(out, contains('最近框架异常：'));
    expect(out, contains('StateError'));
    expect(out, isNot(contains('IMG_20240101_123456')));
    expect(out, isNot(contains('secret.jpg')));
    expect(out, isNot(contains('/storage/emulated')));
  });

  test('上限 20 条：超限丢最旧', () {
    for (var i = 0; i < 25; i++) {
      recordFrameworkError(
          _details(StateError('x'), '#0      f$i (package:a/a.dart:1:1)'));
    }
    expect(frameworkErrors.length, kFrameworkErrorCap);
    expect(frameworkErrors.first.frames.first, contains('f5'),
        reason: '最旧的 5 条被挤出');
    expect(frameworkErrors.last.frames.first, contains('f24'));
  });

  test('类型名与首帧都相同的连续异常只存一条', () {
    recordFrameworkError(_details(StateError('a'),
        '#0      same (package:a/a.dart:1:1)\n#1      other (package:a/b.dart:2:2)'));
    recordFrameworkError(_details(
        StateError('b'),
        '#0      same (package:a/a.dart:1:1)\n#1      another (package:a/c.dart:3:3)'));
    expect(frameworkErrors.length, 1, reason: '消息与更深帧不同仍算同一条（只比类型名+首帧）');
    recordFrameworkError(
        _details(StateError('c'), '#0      different (package:a/a.dart:1:1)'));
    expect(frameworkErrors.length, 2, reason: '首帧不同=新条目');
  });

  test('导出含类型名与栈前 5 帧，第 6 帧起不出现', () {
    recordFrameworkError(_details(RangeError('r'), _frames(8)));
    final out = _export();
    expect(out, contains('RangeError'));
    for (var i = 0; i < 5; i++) {
      expect(out, contains('#$i '));
    }
    expect(out, isNot(contains('#5')));
  });

  test('缓冲为空时导出不带「最近框架异常」节', () {
    expect(_export(), isNot(contains('最近框架异常')));
  });

  test('release 转发的 trace 不含消息/上下文/采集器，异常类型名是纯类型名', () {
    final details = FlutterErrorDetails(
      exception: StateError('Bad state: IMG_20240101_123456.jpg 解码失败'),
      stack: StackTrace.fromString('#0      decode (package:a/a.dart:1:1)'),
      context: DiagnosticsProperty<String>('path', '/storage/emulated/0/DCIM/secret.jpg'),
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<String>('ocr', 'IMG_20240101_123456.jpg 的识别原文'),
      ],
    );
    final trace = frameworkErrorTrace(details);
    final lines = trace.toString().split('\n').where((l) => l.trim().isNotEmpty).toList();
    expect(lines, isNotEmpty);
    for (final line in lines) {
      expect(line, isNot(contains('IMG_20240101_123456')));
      expect(line, isNot(contains('/storage/emulated')));
      expect(line, isNot(contains('解码失败')));
    }
    expect(details.exception.runtimeType.toString(), 'StateError');
  });

  test('release 转发的 trace 恰取栈前 5 帧', () {
    final trace = frameworkErrorTrace(_details(StateError('x'), _frames(12)));
    final lines = trace.toString().split('\n').where((l) => l.trim().isNotEmpty).toList();
    expect(lines.length, 5);
    for (var i = 0; i < 5; i++) {
      expect(lines[i], contains('#$i '));
    }
    expect(trace.toString(), isNot(contains('#5 ')));
  });

  test('recordFrameworkError 与 frameworkErrorTrace 取同一类型与帧', () {
    final details = _details(RangeError('r'), _frames(9));
    recordFrameworkError(details);
    final entry = frameworkErrors.last;
    final traceLines = frameworkErrorTrace(details)
        .toString()
        .split('\n')
        .where((l) => l.trim().isNotEmpty)
        .toList();
    expect(entry.type, details.exception.runtimeType.toString());
    expect(entry.frames, traceLines);
    expect(traceLines.length, 5);
  });



  // ---- LOG-GUARD（2026-11-30）未捕获异步错误诊断 ----

  test('LOG-GUARD(v): recordUncaughtError 只存类型与前五帧，消息不进诊断导出', () {
    recordUncaughtError(StateError('SECRET-MARKER'),
        StackTrace.fromString('a\nb\nc\nd\ne\nf\ng'));
    final out = _export();
    expect(out, contains('最近框架异常：'));
    expect(out, contains('StateError'));
    expect(out, isNot(contains('SECRET-MARKER')),
        reason: '未捕获错误的消息永不进诊断导出');
    final frameLines = out.split('\n').where((l) => l.startsWith('   a')).length +
        out.split('\n').where((l) => l.startsWith('   b')).length +
        out.split('\n').where((l) => l.startsWith('   c')).length +
        out.split('\n').where((l) => l.startsWith('   d')).length +
        out.split('\n').where((l) => l.startsWith('   e')).length +
        out.split('\n').where((l) => l.startsWith('   f')).length +
        out.split('\n').where((l) => l.startsWith('   g')).length;
    expect(frameLines, lessThanOrEqualTo(kFrameworkErrorFrames),
        reason: '最多 5 帧，第 6 帧起不出现');
  });

  test('LOG-GUARD(vi): 公共帧 helper 对长栈最多返回 kFrameworkErrorFrames 个非空帧', () {
    final frames = frameworkErrorFramesFor(
        StackTrace.fromString('a\nb\nc\nd\ne\nf\ng'));
    expect(frames.length, kFrameworkErrorFrames);
    expect(frames, ['a', 'b', 'c', 'd', 'e']);
    expect(frameworkErrorFramesFor(StackTrace.fromString('a\n\nb')), ['a', 'b']);
  });

  test('main.dart 的 FlutterError.onError 首句记录，先于 debug/release 分流', () {
    final src = File('lib/main.dart').readAsStringSync();
    final start = src.indexOf('FlutterError.onError = (details) {');
    expect(start, greaterThanOrEqualTo(0));
    final handler = src.substring(start, src.indexOf('};', start));
    final record = handler.indexOf('recordFrameworkError(details);');
    final branch = handler.indexOf('if (kDebugMode)');
    expect(record, greaterThan(0), reason: 'handler 须调用 recordFrameworkError');
    expect(branch, greaterThan(record), reason: '记录须先于 debug/release 分流（两模式都记）');
  });
}
