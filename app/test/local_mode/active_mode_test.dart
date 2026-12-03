import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// 偏好平台故障注入沿用现有传递依赖。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';

void main() {
  group('ActiveModePrefs', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('默认值=cloud（mock SharedPreferences 空）', () async {
      final mode = await ActiveModePrefs.current();
      expect(mode, ActiveMode.cloud);
    });

    test('N2：档位未知或类型损坏时保守选本地，禁止云出站', () async {
      for (final value in <Object>['invalid_mode', 1]) {
        SharedPreferences.setMockInitialValues({'active_mode': value});
        expect(await ActiveModePrefs.current(), ActiveMode.local);
        expect(await ActiveModePrefs.dbFileName(), 'album_local_egg2.db');
      }
    });

    test('N2：偏好读取失败时出站链路与库文件 fail-closed，启动展示仍默认云', () async {
      final platform = SharedPreferencesStorePlatform.instance;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = _ReadFailureStore();
      addTearDown(() {
        SharedPreferencesStorePlatform.instance = platform;
        SharedPreferences.resetStatic();
      });
      expect(await ActiveModePrefs.displayCurrent(), ActiveMode.cloud,
          reason: '启动展示无出站风险，保持默认云档');
      expect(await ActiveModePrefs.current(), ActiveMode.local,
          reason: '潜在出站链路必须 fail-closed');
      expect(await ActiveModePrefs.dbFileName(), 'album_local_egg2.db');
    });

    test('N2：档位损坏时出站严格入口绝不返云', () async {
      SharedPreferences.setMockInitialValues({'active_mode': 1});
      expect(await ActiveModePrefs.current(), ActiveMode.local);
    });

    test('setActiveMode(local) 后 current() 返 local', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final mode = await ActiveModePrefs.current();
      expect(mode, ActiveMode.local);
    });

    test('dbFileName() cloud→album.db', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      final fileName = await ActiveModePrefs.dbFileName();
      expect(fileName, 'album.db');
    });

    test('dbFileName() local→album_local_egg2.db', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final fileName = await ActiveModePrefs.dbFileName();
      expect(fileName, 'album_local_egg2.db');
    });

    test('往返切换数据不丢（指针独立于数据）', () async {
      // 设 local 档
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final sp = await SharedPreferences.getInstance();
      await sp.setString('test_key', 'test_value');

      // 切回 cloud
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);

      // 值仍在
      final value = sp.getString('test_key');
      expect(value, 'test_value');
    });

    test('strictMode() cloud 档下恒 false', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      final sp = await SharedPreferences.getInstance();
      await sp.setBool('strict_mode', true); // 即使设了 true

      final strict = await ActiveModePrefs.strictMode();
      expect(strict, false); // cloud 档恒非严格
    });

    test('strictMode() local 档下默认 false', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final strict = await ActiveModePrefs.strictMode();
      expect(strict, false);
    });

    test('strictMode() local 档下 setStrictMode(true) 后返 true', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      await ActiveModePrefs.setStrictMode(true);
      final strict = await ActiveModePrefs.strictMode();
      expect(strict, true);
    });

    test('space() v1 恒返 egg2', () async {
      final space = await ActiveModePrefs.space();
      expect(space, ActiveSpace.egg2);
    });
  });
}

class _ReadFailureStore extends InMemorySharedPreferencesStore {
  _ReadFailureStore() : super.withData({});

  @override
  Future<Map<String, Object>> getAll() async => throw StateError('偏好读取失败');
}
