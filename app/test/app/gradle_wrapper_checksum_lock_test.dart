import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// M10 分发一半：wrapper 分发包必须钉 sha256，且 URL 仅走 https。
void main() {
  test('M10 gradle-wrapper.properties：distributionSha256Sum 为 64 位十六进制且 distributionUrl 为 https', () {
    final text = File('android/gradle/wrapper/gradle-wrapper.properties')
        .readAsStringSync();
    expect(
      RegExp(r'^distributionSha256Sum=[0-9a-f]{64}$', multiLine: true)
          .allMatches(text),
      hasLength(1),
    );
    expect(
      RegExp(r'^distributionUrl=https\\://', multiLine: true).hasMatch(text),
      isTrue,
    );
  });
}
