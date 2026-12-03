// R2-2a 图片缓存上限配置锁：configureImageCache() 是 main.dart 生产代码
// 真实表面（提取成顶层函数即为可测，main_startup_guard_test.dart 同层先例）。
// F2（详情页 cacheWidth 1440）解码宽不可观测，无可断言的 widget 面——
// 不硬造测试，设备轮承担。
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('configureImageCache 置 300MB/1500 张上限（默认 100MB/1000 张太省）',
      () {
    // imageCache 是全局单例，触碰的两个字段在用例尾还原，保持 hermetic
    // （main_startup_guard_test.dart 同款纪律）。
    final cache = PaintingBinding.instance.imageCache;
    final savedBytes = cache.maximumSizeBytes;
    final savedCount = cache.maximumSize;
    addTearDown(() {
      cache.maximumSizeBytes = savedBytes;
      cache.maximumSize = savedCount;
    });

    configureImageCache();

    expect(cache.maximumSizeBytes, 300 << 20);
    expect(cache.maximumSize, 1500);
  });
}
