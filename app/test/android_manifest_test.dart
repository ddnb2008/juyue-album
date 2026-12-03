import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// AndroidManifest 安全守卫：禁止自动备份，防止 agent 会话/OCR/人脸向量等敏感数据
/// 被设备云备份上传。
void main() {
  test('AndroidManifest 必须声明 allowBackup=false', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android:allowBackup="false"'));
  });
}
