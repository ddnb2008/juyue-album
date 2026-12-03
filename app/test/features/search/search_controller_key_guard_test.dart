/// #53：ApiKeysStore.load 的 SP 通道故障必须落 SearchController 的 error 相位，
/// 不能在 try 外裸抛（release R8/SP 通道死同族）。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:juyue_album/features/search/search_controller.dart';

class _DeadReadStore extends InMemorySharedPreferencesStore {
  _DeadReadStore() : super.empty();

  @override
  Future<Map<String, Object>> getAll() async =>
      throw PlatformException(code: 'dead-channel');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('SP 读失败 → search 进 error 相位而非裸抛', () async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _DeadReadStore();
    final container = ProviderContainer();
    addTearDown(() {
      container.dispose();
      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues({});
    });
    final controller = container.read(albumSearchControllerProvider.notifier);
    await controller.search('测试检索');
    final state = container.read(albumSearchControllerProvider);
    expect(state.phase, SearchPhase.error);
    expect(state.error, contains('dead-channel'));
  });
}
