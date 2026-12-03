/// 开源收口 T1 接线锁：四个私有 MaaS 端点只从 AppSecrets 取，源码与模板不留私有主机。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/config/app_secrets.dart';

void main() {
  test('四个私有端点常量取自 AppSecrets', () {
    expect(AppConfig.textEmbUrl, AppSecrets.textEmbUrl);
    expect(AppConfig.plusBaseUrl, AppSecrets.plusBaseUrl);
    expect(AppConfig.namingUrl, AppSecrets.namingUrl);
    expect(AppConfig.soUrl, AppSecrets.soUrl);
  });

  test('app_config.dart 不含四个端点的字面地址', () {
    final src = File('lib/core/config/app_config.dart').readAsStringSync();
    for (final field in ['textEmbUrl', 'plusBaseUrl', 'namingUrl', 'soUrl']) {
      expect(src, contains('= AppSecrets.$field;'));
      final decl = src.indexOf('static const String $field');
      expect(decl, greaterThanOrEqualTo(0), reason: '缺少 $field 声明');
      final nextLine = src.indexOf('\n', src.indexOf('\n', decl) + 1);
      final tail = nextLine < 0
          ? src.substring(decl)
          : src.substring(decl, nextLine);
      expect(tail.toLowerCase(), isNot(contains('http')), reason: '$field 附近残留字面地址');
    }
  });

  test('模板文件列出四个字段且默认值为占位地址', () {
    final src = File('lib/core/config/app_secrets_example.dart').readAsStringSync();
    for (final field in ['textEmbUrl', 'plusBaseUrl', 'namingUrl', 'soUrl']) {
      expect(
        src,
        contains('static const String $field = \'https://example.invalid/'),
        reason: '模板缺 $field 占位地址默认值',
      );
    }
  });
}
