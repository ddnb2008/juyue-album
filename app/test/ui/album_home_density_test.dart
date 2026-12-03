/// 批B T3：首页回忆条三态高度与形态回归锁（纯测试任务，lib 零改动）。
///
/// 计划原「内容区高度差 172dp」断言在 sliver 化树态失效（条随内容滚走，
/// 不再占 Expanded 固定区）——控制器裁决改直测 strip 自身 212/40/0 三态
/// 高度 + 172 差值 + 旧形态/依赖源码锚，回归锁意图不变（PREP §4/§9.4）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/album/memories.dart';
import 'package:juyue_album/features/album/memories_display_state.dart';
import 'package:juyue_album/features/classify/day_rows.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show IngestController, IngestPhase, IngestState, ingestControllerProvider, mergedLibraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/ui/widgets/albums_strip.dart';
import 'package:juyue_album/ui/widgets/ingest_status_bar.dart';
import 'package:juyue_album/ui/widgets/memories_strip.dart';
import 'package:juyue_album/ui/widgets/month_group.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

import '../helpers/db_kit.dart';
import '../helpers/ui_kit.dart' show FakePermissionController;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  MemoryGroup oneGroup() => MemoryGroup(
      1, List.generate(4, (i) => testPhotoMeta('t3_g1_$i')));

  /// 相册页夹具（idiom album_page_day_rows_toggle_test）：授权放行 + 受控库 +
  /// 空事件节（CustomScrollView 只挂三根条 sliver，条在台面上）+ 受控回忆组。
  Widget albumFixture({
    required List<MemoryGroup> groups,
    Map<String, Object> prefs = const {},
  }) {
    SharedPreferences.setMockInitialValues(prefs);
    return ProviderScope(
      overrides: [
        permissionControllerProvider
            .overrideWith(() => FakePermissionController()),
        mergedLibraryProvider
            .overrideWith((ref) async => [testPhotoMeta('t3_p1')]),
        ingestControllerProvider.overrideWith(() => _IdleIngest()),
        dayRowsProvider
            .overrideWith((ref) async => <MonthSection<DaySection>>[]),
        memoriesProvider.overrideWith((ref) async => groups),
      ],
      // UniqueKey：pumpWidget 换夹具时强换元素树——否则同型 widget 原位复用
      // State（initState/日期读盘不重跑），三态夹具会互相污染。
      child: MaterialApp(home: AlbumPage(key: UniqueKey())),
    );
  }

  void fixViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(392, 872);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  double stripHeight(WidgetTester tester, {bool skipOffstage = true}) =>
      tester
          .getSize(find.byType(MemoriesStrip, skipOffstage: skipOffstage))
          .height;

  testWidgets('展开高度 212：空键 + 有回忆组（1 组）', (tester) async {
    fixViewport(tester);
    await tester.pumpWidget(albumFixture(groups: [oneGroup()]));
    await tester.pumpAndSettle();

    expect(stripHeight(tester), 212);
    expect(find.text('今日回忆'), findsOneWidget);
  });

  testWidgets('胶囊高度 40：同日预置', (tester) async {
    fixViewport(tester);
    await tester.pumpWidget(albumFixture(
        groups: [oneGroup()],
        prefs: {kMemoriesLastExpandedDateKey: memoryDateKey(DateTime.now())}));
    await tester.pumpAndSettle();

    expect(stripHeight(tester), 40);
    expect(find.text('今日回忆 · 1 组'), findsOneWidget);
  });

  testWidgets('高度差 172：展开 212 − 胶囊 40（收起还给照片的首屏空间锁）', (tester) async {
    fixViewport(tester);
    await tester.pumpWidget(albumFixture(groups: [oneGroup()]));
    await tester.pumpAndSettle();
    final expanded = stripHeight(tester);

    await tester.pumpWidget(albumFixture(
        groups: [oneGroup()],
        prefs: {kMemoriesLastExpandedDateKey: memoryDateKey(DateTime.now())}));
    await tester.pumpAndSettle();
    final collapsed = stripHeight(tester);

    expect(expanded, 212);
    expect(collapsed, 40);
    expect(expanded - collapsed, 172);
  });

  testWidgets('0 组：条在但高度 0，无文案，日期键不写', (tester) async {
    fixViewport(tester);
    await tester.pumpWidget(albumFixture(groups: <MemoryGroup>[]));
    await tester.pumpAndSettle();

    // 0 高 sliver 的 geometry.visible=false，默认 finder（skipOffstage）
    // 沿 Viewport.debugVisitOnstageChildren 会整支跳过——此处断言
    // 「结构在树、高度 0」须 skipOffstage:false 直查。
    expect(find.byType(MemoriesStrip, skipOffstage: false), findsOneWidget);
    expect(stripHeight(tester, skipOffstage: false), 0);
    expect(find.text('今日回忆'), findsNothing);

    final sp = await SharedPreferences.getInstance();
    expect(sp.getString(kMemoriesLastExpandedDateKey), isNull);
  });

  testWidgets('邻存结构存活：状态条/相册条/分组标签各一（固定区未被拆）', (tester) async {
    fixViewport(tester);
    await tester.pumpWidget(albumFixture(groups: [oneGroup()]));
    await tester.pumpAndSettle();

    // 两根邻存条空闲时 AnimatedSize 收成 0 高 sliver（geometry.visible=false
    // 被默认 finder 跳过）——结构存活断言用 skipOffstage:false 查树。
    expect(find.byType(IngestStatusBar, skipOffstage: false), findsOneWidget);
    expect(find.byType(AlbumsStrip, skipOffstage: false), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is TextTabs<GroupBy>),
        findsOneWidget);
  });

  test('源码锚：三态形态在位、旧形态不复辟（memories_strip.dart）', () {
    final src = File('lib/ui/widgets/memories_strip.dart').readAsStringSync();
    expect(src.contains('PageView'), isTrue,
        reason: '展开态应走 PageView 大卡');
    expect(src.contains('shouldExpandMemories'), isTrue,
        reason: '应复用 memories_display_state 日期门，不自行重实现');
    expect(src.contains('Border.all('), isFalse, reason: '1dp 描边盒禁复辟');
    expect(src.contains('SizedBox(width: 56, height: 56)'), isFalse,
        reason: '56px 小方图禁复辟');
    expect(src.contains('ListView.separated'), isFalse,
        reason: '旧横向 ListView.separated 禁复辟');
  });

  test('pubspec 锚：回忆条重设计零新增依赖（无 carousel_slider/story_view）', () {
    final src = File('pubspec.yaml').readAsStringSync();
    expect(src.contains('carousel_slider'), isFalse);
    expect(src.contains('story_view'), isFalse);
  });
}


/// 2026-11-21：本文件只验回忆条三态高度，不验扫描/增量——固定空闲摄入态，
/// 避免真实 IngestController 在测试环境启动 MediaStore 变更监听造成
/// pumpAndSettle 挂起（无平台通道返回的伪忙碌）。
class _IdleIngest extends IngestController {
  @override
  IngestState build() => const IngestState(
      reconciled: true, phase: IngestPhase.idle, hasLibrary: true);

  @override
  void ensureAutoSync() {}

  @override
  void runIncrementalNow() {}
}
