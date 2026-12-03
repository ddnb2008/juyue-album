// B1 — 回忆条日期门控状态机 + 持久化测试。
//
// 覆盖：shouldExpandMemories 纯函数 + memoryDateKey 格式 + MemoriesDateStore 真 SP 读写。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/album/memories_display_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('memoryDateKey', () {
    test('闰日 2028-02-29 零填充', () {
      expect(memoryDateKey(DateTime(2028, 2, 29)), '2028-02-29');
    });

    test('普通日 2026-02-28 零填充', () {
      expect(memoryDateKey(DateTime(2026, 2, 28)), '2026-02-28');
    });

    test('月初/年初补零', () {
      expect(memoryDateKey(DateTime(2026, 1, 1)), '2026-01-01');
    });
  });

  group('shouldExpandMemories', () {
    final now = DateTime(2026, 11, 9, 14, 30);

    test('lastShown null → true（首次）', () {
      expect(
        shouldExpandMemories(now: now, lastShown: null, groupCount: 3),
        isTrue,
      );
    });

    test('同日 → false', () {
      final lastShown = memoryDateKey(now);
      expect(
        shouldExpandMemories(now: now, lastShown: lastShown, groupCount: 3),
        isFalse,
      );
    });

    test('昨天 → true（跨日）', () {
      final yesterday = memoryDateKey(now.subtract(const Duration(days: 1)));
      expect(
        shouldExpandMemories(now: now, lastShown: yesterday, groupCount: 3),
        isTrue,
      );
    });

    test('去年同月同日 → true（跨日）', () {
      final lastYear = memoryDateKey(DateTime(now.year - 1, now.month, now.day));
      expect(
        shouldExpandMemories(now: now, lastShown: lastYear, groupCount: 3),
        isTrue,
      );
    });

    test('未来日期 → true（fail-open）', () {
      final future = memoryDateKey(now.add(const Duration(days: 7)));
      expect(
        shouldExpandMemories(now: now, lastShown: future, groupCount: 3),
        isTrue,
      );
    });

    test('空串 → true（fail-open）', () {
      expect(
        shouldExpandMemories(now: now, lastShown: '', groupCount: 3),
        isTrue,
      );
    });

    test('脏串 → true（fail-open）', () {
      expect(
        shouldExpandMemories(now: now, lastShown: 'not-a-date', groupCount: 3),
        isTrue,
      );
    });

    test('非规范日期串（无连字符）→ true，不得被解析成今天', () {
      for (final dirty in ['20261109', '2026-11-9', '2026-11-09T08:00:00']) {
        expect(
          shouldExpandMemories(now: now, lastShown: dirty, groupCount: 3),
          isTrue,
          reason: '"$dirty" 不是 memoryDateKey 写出的格式',
        );
      }
    });

    test('带时区偏移的串 → true，不得按 UTC 日漂移成今天', () {
      // DateTime.parse 会把 '2026-11-08T23:00:00-08:00' 转成 UTC 的 11-09。
      expect(
        shouldExpandMemories(
          now: now,
          lastShown: '2026-11-08T23:00:00-08:00',
          groupCount: 3,
        ),
        isTrue,
      );
    });

    test('groupCount == 0 → false（纯函数无副作用，不调 store）', () {
      // 即使 lastShown null，groupCount=0 也直接返 false；
      // 纯函数不接触 SP，这里只验证返回值。
      expect(
        shouldExpandMemories(now: now, lastShown: null, groupCount: 0),
        isFalse,
      );
    });

    test('跨年 2026-12-31 → 2027-01-01 → true', () {
      final newYear = DateTime(2027, 1, 1, 9, 0);
      final lastShown = memoryDateKey(DateTime(2026, 12, 31));
      expect(
        shouldExpandMemories(now: newYear, lastShown: lastShown, groupCount: 1),
        isTrue,
      );
    });
  });

  group('MemoriesDateStore', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('首次 null → markExpandedToday → 同日读回该键', () async {
      final store = MemoriesDateStore();
      final before = await store.lastExpandedDate();
      expect(before, isNull);

      final now = DateTime(2026, 11, 9, 10, 0);
      await store.markExpandedToday(now);

      final after = await store.lastExpandedDate();
      expect(after, memoryDateKey(now));
    });

    test('预置旧日 → 读出旧值', () async {
      final oldKey = '2026-01-01';
      SharedPreferences.setMockInitialValues({
        kMemoriesLastExpandedDateKey: oldKey,
      });
      final store = MemoriesDateStore();
      final read = await store.lastExpandedDate();
      expect(read, oldKey);
    });
  });

  group('memoriesSessionExpandedProvider', () {
    test('非 autoDispose 且初值为 null', () {
      // autoDispose 会在切 tab 重算时把「当日首次」误判回来。
      expect(memoriesSessionExpandedProvider, isA<StateProvider<bool?>>());
      expect(
        memoriesSessionExpandedProvider,
        isNot(isA<AutoDisposeStateProvider<bool?>>()),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(memoriesSessionExpandedProvider), isNull);
      container.read(memoriesSessionExpandedProvider.notifier).state = false;
      expect(container.read(memoriesSessionExpandedProvider), isFalse);
    });
  });
}
