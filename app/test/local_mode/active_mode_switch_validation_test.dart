import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/local_mode/active_mode.dart';

/// setActiveMode cloud→local 缺文件校验（plan 2026-11-06-release-slim-smoke T2）：
/// 缺文件阻断切换并给出中文清单+推送目录；文件齐全放行；local→cloud 永不阻断。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('active_mode_switch_test_');
    // path_provider 插件 mock：应用支持目录 → tempDir（checkLocalModeFiles 实际走查）
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => tempDir.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  void stageFiles(List<String> names) {
    final dir = Directory(p.join(tempDir.path, 'models', 'egg2'))
      ..createSync(recursive: true);
    for (final name in names) {
      File(p.join(dir.path, name)).writeAsStringSync('x');
    }
  }

  group('setActiveMode 本地模式切换校验', () {
    test('全缺：阻断切换，文案含四件文件名+推送目录，档位仍 cloud', () async {
      await expectLater(
        ActiveModePrefs.setActiveMode(ActiveMode.local),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('本地模式缺文件'),
            contains('egg_vocab_matrix.bin'),
            contains('egg_vocab_list.json'),
            contains('egg_anchors.bin'),
            contains('tokenizer.json'),
            contains(p.join(tempDir.path, 'models', 'egg2')),
          ),
        )),
      );
      // 切换未发生：指针仍是 cloud
      expect(await ActiveModePrefs.current(), ActiveMode.cloud);
    });

    test('部分缺失：文案只列缺的（缺一补一）', () async {
      stageFiles(['egg_vocab_matrix.bin', 'egg_vocab_list.json']);
      await expectLater(
        ActiveModePrefs.setActiveMode(ActiveMode.local),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          // T9⑦ 断言收紧：全串双名样例（join 形态+推送路径全串逐字节锁定）
          '本地模式缺文件：egg_anchors.bin、tokenizer.json，'
              '请推送到 ${tempDir.path}/models/egg2/',
        )),
      );
      expect(await ActiveModePrefs.current(), ActiveMode.cloud);
    });

    test('多文件 join 形态：两件缺件以「、」连接+推送路径全串（T9⑦）', () async {
      // 只缺两件词表文件：清单按检查序 join，路径全串逐字节锁定
      stageFiles(['egg_anchors.bin', 'tokenizer.json']);
      await expectLater(
        ActiveModePrefs.setActiveMode(ActiveMode.local),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          '本地模式缺文件：egg_vocab_matrix.bin、egg_vocab_list.json，'
              '请推送到 ${tempDir.path}/models/egg2/',
        )),
      );
      expect(await ActiveModePrefs.current(), ActiveMode.cloud);
    });

    test('文件齐全：切换成功 current()=local', () async {
      stageFiles([
        'egg_vocab_matrix.bin',
        'egg_vocab_list.json',
        'egg_anchors.bin',
        'tokenizer.json',
      ]);
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      expect(await ActiveModePrefs.current(), ActiveMode.local);
    });

    test('local→cloud 永不阻断（文件事后删除仍可切回）', () async {
      stageFiles([
        'egg_vocab_matrix.bin',
        'egg_vocab_list.json',
        'egg_anchors.bin',
        'tokenizer.json',
      ]);
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      // 事后文件被删：切回 cloud 不得被校验卡住
      await tempDir.delete(recursive: true);
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      expect(await ActiveModePrefs.current(), ActiveMode.cloud);
    });
  });
}
