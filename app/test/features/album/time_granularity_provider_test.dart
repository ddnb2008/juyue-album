import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/album/time_granularity.dart';

void main() {
  group('TimeGranularityController', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('默认值为 day', () async {
      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);
      await controller.load();

      expect(container.read(timeGranularityProvider), TimeGranularity.day);
    });

    test('持久化保存到 SharedPreferences', () async {
      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);

      await controller.set(TimeGranularity.week);
      expect(container.read(timeGranularityProvider), TimeGranularity.week);

      // 验证持久化
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('album_grid_granularity'), 'week');
    });

    test('从 SharedPreferences 加载保存的值', () async {
      SharedPreferences.setMockInitialValues({
        'album_grid_granularity': 'month',
      });

      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);
      await controller.load();

      expect(container.read(timeGranularityProvider), TimeGranularity.month);
    });

    test('set 方法更新状态', () async {
      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);

      await controller.set(TimeGranularity.week);
      expect(container.read(timeGranularityProvider), TimeGranularity.week);

      await controller.set(TimeGranularity.month);
      expect(container.read(timeGranularityProvider), TimeGranularity.month);

      await controller.set(TimeGranularity.day);
      expect(container.read(timeGranularityProvider), TimeGranularity.day);
    });

    test('旧键存在但新键不存在时使用默认值 day', () async {
      // 模拟回滚时代的残留旧键
      SharedPreferences.setMockInitialValues({
        'time_granularity': 'month', // 旧键=毒值
      });

      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);
      await controller.load();

      // 旧键永不读取 → 默认 day
      expect(container.read(timeGranularityProvider), TimeGranularity.day);
    });

    test('新键无效值时使用默认值 day', () async {
      SharedPreferences.setMockInitialValues({
        'album_grid_granularity': 'invalid_value',
      });

      final container = ProviderContainer();
      final controller = container.read(timeGranularityProvider.notifier);
      await controller.load();

      expect(container.read(timeGranularityProvider), TimeGranularity.day);
    });
  });
}