// FixB 接线负锁：启动期门闸/手动 force/暂停钩子/调试吞错/启动文案/注释范围。
// 这些都是跨文件接线点，scoped widget 测试不易触达；用源级锁防止后续改动
// 悄悄把接线摘掉（仓库既有 idiom = t5_stage_slug_lock_test.dart）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String read(String path) => File(path).readAsStringSync();

void main() {
  test('main.dart：两个迁移串成一条 startupGate 且先于 runApp 赋值', () {
    final src = read('lib/main.dart');
    final gate = src.indexOf('PipelineController.startupGate = () async {');
    final tall = src.indexOf('[tall-thumb-migration] startup hook error', gate);
    final blockId = src.indexOf('[ocr-blockid-migration] startup hook error', tall);
    final runApp = src.indexOf('runApp(UncontrolledProviderScope(', blockId);
    expect(gate, greaterThanOrEqualTo(0), reason: '启动门闸必须赋值');
    expect(tall, greaterThan(gate), reason: '长图迁移必须在同一条链里');
    expect(blockId, greaterThan(tall), reason: 'blockId 迁移紧随其后');
    expect(runApp, greaterThan(blockId), reason: '门闸必须在 runApp 前就位');
    expect(src.split('PipelineController.startupGate =').length - 1, 1,
        reason: '只允许一条串行启动链，不得退回两个并发 unawaited');
  });

  test('main.dart：失败文案不指向不存在的设置入口；启动窗口注释写明真实覆盖',
      () {
    final src = read('lib/main.dart');
    expect(src.contains('请检查设备存储空间是否充足'), isTrue);
    expect(src.contains('在设置中重建资料库'), isFalse,
        reason: '设置页没有「重建资料库」入口，不得再骗用户');
    expect(src.contains('只覆盖首帧 build 期间的构建错误'), isTrue);
    expect(src.contains('两处迁移、权限刷新、首轮管线'), isTrue,
        reason: '注释必须说明初始化发生在启动窗口之外');
  });

  test('main.dart：debugModality/Naming/DedupPre 三个 unawaited 块均有 catch',
      () {
    final src = read('lib/main.dart');
    for (final cmd in ['debugModality', 'debugNaming', 'debugDedupPre']) {
      final start = src.indexOf("case '$cmd':");
      expect(start, greaterThanOrEqualTo(0), reason: '$cmd 指令须存在');
      final body = src.substring(start, src.indexOf("}());", start) + 4);
      expect(body.contains('try {'), isTrue, reason: '$cmd 缺 try');
      expect(body.contains('debugPrint(\'[album-debug] $cmd 失败: \$e\')'),
          isTrue, reason: '$cmd 缺失败日志');
    }
  });

  test('两个手动重试入口走 requestManualRetry（内部 force）；自动入口保持非 force', () {
    final album = read('lib/ui/pages/album_page.dart');
    final settings = read('lib/ui/pages/settings_page.dart');
    final controller = read('lib/features/pipeline/pipeline_controller.dart');
    expect(album.contains('requestManualRetry()'), isTrue,
        reason: '失败横幅重试必须走排队+清零连败计数入口');
    expect(settings.contains('requestManualRetry()'), isTrue,
        reason: '设置页「继续整理」必须走同一排队入口');
    expect(controller.contains('await runIfNeeded(force: true)'), isTrue,
        reason: 'requestManualRetry 非扫描态仍清零连败计数并绕过暂停门');
    expect(album.contains('if (s == AppLifecycleState.paused)'), isTrue);
    expect(album.contains('notePaused()'), isTrue,
        reason: '切后台只记录，不取消执行');
    expect(album.contains('runIfNeeded(force: false)'), isFalse);
  });
}
