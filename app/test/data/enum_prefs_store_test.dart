/// EnumPrefsStore 三态读档+守卫写档回归（review-v3 修环）：
/// 通道死→loadOrNull null/load 默认档/save false，全部不抛；
/// 健康路径往返照常；缺键=默认档（非 null，首装瓦片显示默认档）。
///
/// 打的是真接缝：shared_preferences 2.5.6 的 getInstance/setString 全部路由
/// SharedPreferencesStorePlatform.instance（旧 MethodChannel mock 对 2.5.x 空转）。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// 偏好平台故障注入沿用现有传递依赖。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:juyue_album/data/enum_prefs_store.dart';
import 'package:juyue_album/data/ocr/ocr_mode.dart';

/// 全抛通道：getAll/setValue 都抛 PlatformException（签名对齐 2.4.2 接口）。
class _DeadChannelStore extends InMemorySharedPreferencesStore {
  _DeadChannelStore() : super.empty();

  @override
  Future<Map<String, Object>> getAll() async =>
      throw PlatformException(code: 'dead-channel');

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      throw PlatformException(code: 'dead-channel');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  void installDeadChannel() {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _DeadChannelStore();
  }

  test('SP 通道死 → OcrModeStore.load 返回默认档 offline 不抛（枚举首项兜底）',
      () async {
    installDeadChannel();
    expect(await OcrModeStore.load(), OcrMode.offline);
  });

  test('SP 通道死 → loadOrNull 返回 null（删 try/catch 本测红）', () async {
    installDeadChannel();
    const ocrStore = EnumPrefsStore<OcrMode>('ocr_mode', OcrMode.values);
    expect(await ocrStore.loadOrNull(), isNull);
  });

  test('SP 通道死 → save 返回 false 且不抛', () async {
    installDeadChannel();
    expect(await OcrModeStore.save(OcrMode.online), isFalse);
  });

  test('健康路径往返：写入 online 回读 online（load 与 loadOrNull 同值）', () async {
    await OcrModeStore.save(OcrMode.online);
    expect(await OcrModeStore.load(), OcrMode.online);
    const ocrStore = EnumPrefsStore<OcrMode>('ocr_mode', OcrMode.values);
    expect(await ocrStore.loadOrNull(), OcrMode.online);
  });

  test('健康缺键：load 与 loadOrNull 都返默认档（非 null——首装瓦片显示默认档）',
      () async {
    const ocrStore = EnumPrefsStore<OcrMode>('ocr_mode', OcrMode.values);
    expect(await ocrStore.load(), OcrMode.offline);
    expect(await ocrStore.loadOrNull(), OcrMode.offline);
  });
  test('健康路径：另键同名 enum 隔离——写 ocr_mode 不污染另一实例', () async {
    await OcrModeStore.save(OcrMode.online);
    const other = EnumPrefsStore<OcrMode>('ocr_mode_v2', OcrMode.values);
    expect(await other.load(), OcrMode.offline,
        reason: '不同键的 EnumPrefsStore 实例互不串档');
    expect(await OcrModeStore.load(), OcrMode.online);
  });

  test('健康路径：未知值落默认档而非抛（枚举兜底契约）', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ocr_mode', 'unknown_value');
    expect(await OcrModeStore.load(), OcrMode.offline,
        reason: '坏档位不能让设置页/管线读档抛异常');
  });

}
