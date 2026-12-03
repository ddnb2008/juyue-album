/// fcClusterUrl 默认值接线锁（2026-11-19 用户令）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/config/app_secrets.dart';

void main() {
  // 只锁「默认值取自 AppSecrets」这条接线：默认被改回 '' 则本测红（secrets 非空时），
  // 用户按逃生口把 secrets 留空串则两端皆空仍绿，测试不依赖 secrets 具体内容。
  test('fcClusterUrl 默认值接线=AppSecrets.fcClusterUrl（fromEnvironment defaultValue 流通）', () {
    expect(AppConfig.fcClusterUrl, AppSecrets.fcClusterUrl);
  });
}
