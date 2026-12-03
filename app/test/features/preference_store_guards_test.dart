/// #54：六处 UI 偏好 store 的 SP 通道死守卫回归。
/// 失败注入打真接缝（SharedPreferencesStorePlatform.instance），
/// 与 test/data/enum_prefs_store_test.dart 同 idiom——MethodChannel mock 空转。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:juyue_album/features/album/time_granularity.dart';
import 'package:juyue_album/features/scan/album_layout.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show albumMergeSettingsProvider, AlbumMergeSettings;
import 'package:juyue_album/ui/pages/search_sheet.dart' show SearchHistoryStore;
import 'package:juyue_album/ui/pages/settings_page.dart'
    show advancedGroupingProvider;

class _DeadChannelStore extends InMemorySharedPreferencesStore {
  _DeadChannelStore() : super.empty();

  @override
  Future<Map<String, Object>> getAll() async =>
      throw PlatformException(code: 'dead-channel');

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      throw PlatformException(code: 'dead-channel');

  @override
  Future<bool> remove(String key) async =>
      throw PlatformException(code: 'dead-channel');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _DeadChannelStore();
  });

  tearDown(() {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
  });

  test('SP 通道死 → 五种 provider 偏好保默认、读写均不抛', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(albumLayoutProvider.notifier).load();
    expect(container.read(albumLayoutProvider), AlbumLayout.defaultLayout);
    await container.read(albumLayoutProvider.notifier).set(AlbumLayout.grid5);
    expect(container.read(albumLayoutProvider), AlbumLayout.defaultLayout);

    await container.read(timeGranularityProvider.notifier).load();
    expect(container.read(timeGranularityProvider), TimeGranularity.day);
    await container.read(timeGranularityProvider.notifier).set(TimeGranularity.month);
    expect(container.read(timeGranularityProvider), TimeGranularity.day);

    await container.read(albumMergeSettingsProvider.notifier).load();
    expect(container.read(albumMergeSettingsProvider),
        const AlbumMergeSettings(enabled: true, level: 's2'));
    await container.read(albumMergeSettingsProvider.notifier).setEnabled(false);
    await container.read(albumMergeSettingsProvider.notifier).setLevel('s1');
    expect(container.read(albumMergeSettingsProvider),
        const AlbumMergeSettings(enabled: true, level: 's2'));

    final waterfall = container.read(waterfallColumnsProvider.notifier);
    waterfall.set(4);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(waterfallColumnsProvider), 2);

    final grouping = container.read(advancedGroupingProvider.notifier);
    grouping.set(true);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(advancedGroupingProvider), isFalse);
  });

  test('SP 通道死 → 搜索历史读空/写不抛/清不抛', () async {
    // getInstance 自身在死通道下抛，测试用健康实例构造 store 后注入死方法。
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    final sp = await SharedPreferences.getInstance();
    SharedPreferencesStorePlatform.instance = _DeadChannelStore();
    final store = SearchHistoryStore(sp);
    expect(store.load(), isEmpty);
    expect(store.record('海边'), ['海边']);
    await store.clear();
    await Future<void>.delayed(Duration.zero);
  });
}
