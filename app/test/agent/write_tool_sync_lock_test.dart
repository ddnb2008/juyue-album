/// 安全批次 2 S1 源码锁。
///
/// m14：写工具 handler 体内没有 await——async 函数体同步跑完才返回已完成的
/// Future，`Future.timeout` 的定时器永远排在它后面，所以「超时后后台继续落库」
/// 不可能发生，回执才可以如实写「未落库」。任一写 handler 将来引入 await，
/// 本锁先红，届时须重评超时语义与回执口径。
/// D2：单轮预算常量锁（写 5 / 附图 24 / 调用 30 + 附图加载超时）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_tuning.dart';

const _organizePath = 'lib/features/agent/tool_impl_organize.dart';
const _peoplePath = 'lib/features/agent/tool_impl_people.dart';

/// 从 `Future<ToolOutcome> <name>` 定义处起做花括号配对，截出整段函数。
String _function(String src, String name) {
  final at = src.indexOf('Future<ToolOutcome> $name');
  expect(at, greaterThanOrEqualTo(0), reason: '未找到 $name 的定义');
  final open = src.indexOf('{', at);
  expect(open, greaterThanOrEqualTo(0), reason: '$name 无函数体');
  var depth = 0;
  for (var i = open; i < src.length; i++) {
    final c = src[i];
    if (c == '{') depth++;
    if (c == '}') {
      depth--;
      if (depth == 0) return src.substring(at, i + 1);
    }
  }
  fail('$name 花括号不配对');
}

void main() {
  late String organize;
  late String people;

  setUp(() {
    organize = File(_organizePath).readAsStringSync();
    people = File(_peoplePath).readAsStringSync();
  });

  test('m14：写工具 handler 体内无 await（超时不可能打断落库）', () {
    const inOrganize = ['_organizeImpl', 'setFavorite', 'proposeCleanup'];
    const inPeople = [
      '_namePerson',
      '_removePhotoFromPerson',
      '_mergePersons',
      '_splitPerson',
    ];
    for (final n in inOrganize) {
      _expectNoAwait('organize', n, organize);
    }
    for (final n in inPeople) {
      _expectNoAwait('people', n, people);
    }
  });

  test('D2：单轮预算常量锁 5/24/30', () {
    expect(kRoundWriteCap, 5);
    expect(kRoundAttachCap, 24);
    expect(kRoundToolCallCap, 30);
    expect(kAttachTimeout, const Duration(seconds: 5));
  });
}

void _expectNoAwait(String file, String name, String src) {
  final body = _function(src, name);
  // 截取自检：恰含一个函数签名（多跑了就吞进下一个函数）。
  expect(RegExp(r'Future<ToolOutcome>').allMatches(body), hasLength(1),
      reason: '$file/$name 截取越界');
  expect(RegExp(r'\bawait\b').hasMatch(body), isFalse,
      reason: '$file/$name 体内出现 await：超时可能打断落库，须重评 m14 回执口径');
}
