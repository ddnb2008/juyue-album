// B5 U3（CRACK-b9empty）：统一错误空态收敛 EmptyState——
// 1) EmptyState 组件渲染/重试回调；
// 2) 8 处页级 wiring（error 态下「读取失败」+重试钮上屏，裸异常不上屏，
//    重试真触发 provider invalidate 重读）。
// 参考正例：classify_page 既有错误态测试 idiom（定长推进 + takeException）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/album/time_granularity.dart'
    show adaptiveWeekRowsProvider, dayRowsProvider, monthRowsProvider;
import 'package:juyue_album/ui/pages/album_page.dart'
    show visualVecsProvider;
import 'package:juyue_album/features/album/user_albums_provider.dart'
    show userAlbumsProvider;
import 'package:juyue_album/ui/pages/album_detail_page.dart';
import 'package:juyue_album/ui/pages/album_grid_view.dart';
import 'package:juyue_album/ui/pages/albums_list_page.dart';
import 'package:juyue_album/ui/pages/people_page.dart';
import 'package:juyue_album/ui/pages/recycle_bin_page.dart';
import 'package:juyue_album/ui/widgets/empty_state.dart';

/// 定长推进：loading 帧不可 settle；error 异步落地+250ms 淡入在前几帧内
/// 完成，20 帧足够覆盖。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  tester.takeException();
}

/// 重试后同样定长推进（重建+再淡入）。
Future<void> _pumpAfterRetry(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  tester.takeException();
}

void _expectFriendlyError(WidgetTester tester) {
  expect(find.text('读取失败'), findsOneWidget);
  expect(find.text('数据暂时读不出来，请重试。'), findsOneWidget,
      reason: '固定中文说明上屏');
  expect(find.text('重试'), findsOneWidget);
  expect(find.byIcon(Icons.error_outline), findsOneWidget);
  expect(find.textContaining('StateError'), findsNothing,
      reason: '裸异常串不上屏');
}

Future<void> _pumpWithOverrides(
  WidgetTester tester,
  Widget child,
  List<Override> overrides,
) async {
  SharedPreferences.setMockInitialValues({});
  final container = ProviderContainer(overrides: overrides);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(home: child),
  ));
}

/// 三行 provider 恒抛错（album_grid_view 四视图共用），共享重读计数。
List<Override> _gridThrowOverrides(List<int> calls) => [
      dayRowsProvider.overrideWith((ref) async {
        calls[0]++;
        throw StateError('boom');
      }),
      adaptiveWeekRowsProvider.overrideWith((ref) async {
        calls[0]++;
        throw StateError('boom');
      }),
      // 周视图复用事件侧向量供料：空表避免触真实 DB。
      visualVecsProvider.overrideWith((ref) async => const {}),
      monthRowsProvider.overrideWith((ref) async {
        calls[0]++;
        throw StateError('boom');
      }),
    ];

void main() {
  testWidgets('EmptyState 组件：圆底图标+标题+说明渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: EmptyState(
          icon: Icons.error_outline,
          title: '读取失败',
          body: '数据暂时读不出来，请重试。',
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    expect(find.text('读取失败'), findsOneWidget);
    expect(find.text('数据暂时读不出来，请重试。'), findsOneWidget);
  });

  testWidgets('EmptyState 组件：actionLabel 出重试钮且回调触发', (tester) async {
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EmptyState(
          icon: Icons.error_outline,
          title: '读取失败',
          body: '数据暂时读不出来，请重试。',
          actionLabel: '重试',
          onAction: () => calls++,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('重试'));
    expect(calls, 1);
  });

  testWidgets('wiring album_detail_page：错误态统一空态+重试真触发重读', (tester) async {
    var calls = 0;
    await _pumpWithOverrides(tester, const AlbumDetailPage('a1'), [
      albumDetailProvider('a1').overrideWith((ref) async {
        calls++;
        throw StateError('boom');
      }),
    ]);
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls, 1);

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls, 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring albums_list_page：错误态统一空态+重试真触发重读', (tester) async {
    var calls = 0;
    await _pumpWithOverrides(tester, const AlbumsListPage(), [
      userAlbumsProvider.overrideWith((ref) async {
        calls++;
        throw StateError('boom');
      }),
    ]);
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls, 1);

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls, 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring people_page：错误态统一空态+重试真触发重读', (tester) async {
    var calls = 0;
    await _pumpWithOverrides(tester, const PeoplePage(), [
      allPeopleProvider.overrideWith((ref) async {
        calls++;
        throw StateError('boom');
      }),
    ]);
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls, 1);

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls, 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring recycle_bin_page：错误态统一空态+重试真触发重读', (tester) async {
    var calls = 0;
    await _pumpWithOverrides(tester, const RecycleBinPage(), [
      trashListProvider.overrideWith((ref) async {
        calls++;
        throw StateError('boom');
      }),
      purgedExpiredCountProvider.overrideWith((ref) async => 0),
    ]);
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls, 1);

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls, 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring album_grid 日视图：错误态统一空态+重试真触发重读', (tester) async {
    final calls = [0];
    await _pumpWithOverrides(tester, const AlbumGridView(),
        _gridThrowOverrides(calls));
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls[0], 1);

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls[0], 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring album_grid 月视图：错误态统一空态+重试真触发重读', (tester) async {
    final calls = [0];
    await _pumpWithOverrides(tester, const AlbumGridView(),
        _gridThrowOverrides(calls));
    await _settle(tester);
    final before = calls[0]; // 初始日视图已重读一次

    await tester.tap(find.text('月'));
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls[0], before + 1, reason: '切到月视图应触发 monthRows 重读');

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls[0], before + 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring album_grid 周视图：错误态统一空态+重试真触发重读', (tester) async {
    final calls = [0];
    await _pumpWithOverrides(tester, const AlbumGridView(),
        _gridThrowOverrides(calls));
    await _settle(tester);
    final before = calls[0]; // 初始日视图已重读一次

    await tester.tap(find.text('周'));
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls[0], before + 1, reason: '切到周视图应触发 adaptiveWeekRows 重读');

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls[0], before + 2, reason: '重试按钮应触发 provider invalidate 重读');
  });

  testWidgets('wiring album_grid 瀑布流视图：错误态统一空态+重试真触发重读', (tester) async {
    final calls = [0];
    await _pumpWithOverrides(tester, const AlbumGridView(),
        _gridThrowOverrides(calls));
    await _settle(tester);
    final before = calls[0]; // 初始日视图已重读一次

    await tester.tap(find.byTooltip('瀑布流'));
    await _settle(tester);
    _expectFriendlyError(tester);
    expect(calls[0], before + 1, reason: '切到瀑布流应触发 monthRows 重读');

    await tester.tap(find.text('重试'));
    await _pumpAfterRetry(tester);
    expect(calls[0], before + 2, reason: '重试按钮应触发 provider invalidate 重读');
  });
}
