// T6（C 端反馈批 A）：选择态切离自清。
// 覆盖切底栏 tab/切分组视图/切网格粒度/切瀑布版式四条出口清零，
// 以及相册内部导航（详情返回）、确认卡、旋转三条不清的边界。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/agent/agent_tools.dart'
    show CleanupProposal;
import 'package:juyue_album/features/agent/assistant_controller.dart'
    show
        AssistantController,
        AssistantState,
        CardPhase,
        ConfirmCard,
        assistantControllerProvider,
        prefilledPromptProvider;
import 'package:juyue_album/data/llm/agent_client.dart'
    show AgentStreamEvent, AgentCompletion;
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show
        IngestController,
        IngestPhase,
        IngestState,
        appDatabaseProvider,
        libraryVersionProvider,
        ingestControllerProvider,
        libraryProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart'
    show AlbumPage, GroupBy, selectionModeProvider, selectedIdsProvider;
import 'package:juyue_album/ui/pages/home_shell.dart' show HomeShell;
import 'package:juyue_album/ui/pages/photo_detail_page.dart' show PhotoDetailPage;
import 'package:juyue_album/ui/widgets/photo_image.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController;
import '../../agent/scripted_agent_channel.dart' show ScriptedAgentChannel;

/// 固定扫描中的 ingest 替身：压住 AlbumPage.initState 的自动管线触发，
/// 测试库零管线跑动、零网络面（classify_extra_test 同 idiom）。
class _StubIngest extends IngestController {
  @override
  IngestState build() => const IngestState(phase: IngestPhase.scanning);
}

void main() {
  late Directory tmp;
  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    SharedPreferences.setMockInitialValues({'onboarding_done_v1': 'cloud'});
    tmp = Directory.systemTemp.createTempSync('album_selection_autoclear');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}a.db'));
    for (final id in ['p1', 'p2', 'p3']) {
      db.photoMeta.upsert(testPhotoMeta(id));
    }
    container = ProviderContainer(overrides: [
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
      appDatabaseProvider.overrideWith((ref) async => db),
      libraryProvider.overrideWith((ref) async => db.photoMeta.listAll()),
      ingestControllerProvider.overrideWith(() => _StubIngest()),
      // 助手 controller 用离线 channel 替身（生产版 AgentClient 会触网）。
      assistantControllerProvider.overrideWith((ref) => AssistantController.forTest(
          db, ScriptedAgentChannel.single(
              [AgentStreamEvent(done: AgentCompletion('', []))]))),
    ]);
  });

  tearDown(() {
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  void enterSelection() {
    container.read(selectedIdsProvider.notifier).state = {'p1', 'p2'};
    container.read(selectionModeProvider.notifier).state = true;
  }

  void expectCleared(String reason) {
    expect(container.read(selectionModeProvider), isFalse, reason: reason);
    expect(container.read(selectedIdsProvider), isEmpty, reason: reason);
  }

  late GoRouter router;

  /// 本地最小 shell：相册分支=真实 AlbumPage，非相册分支=占位页，
  /// 底栏=真实 HomeShell（切 tab 清选择态的生产接线）。避开生产 router 的
  /// 引导 redirect/path_provider channel/全局单例跨用例残留（测试基建债）。
  Future<void> pumpShell(WidgetTester tester) async {
    router = GoRouter(initialLocation: '/', routes: [
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => HomeShell(navigationShell: shell),
        branches: [
          StatefulShellBranch(routes: [
            GoRoute(path: '/', builder: (_, _) => const AlbumPage(), routes: [
              // 生产详情页：纠正分类走 context.go('/assistant')，是底栏
              // 之外的第二条相册分支出口（scoped review MAJOR）。
              GoRoute(
                  path: 'photo/:id',
                  builder: (_, state) =>
                      PhotoDetailPage(photoId: state.pathParameters['id']!)),
            ]),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
                path: '/stub',
                builder: (_, _) =>
                    const Scaffold(body: Center(child: Text('stub-tab')))),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
                path: '/assistant-stub',
                builder: (_, _) =>
                    const Scaffold(body: Center(child: Text('assistant-tab')))),
          ]),
        ],
      ),
      // 相册横滑条出口目标是 shell 外的 /albums（生产同款分支外 push）。
      GoRoute(
        path: '/albums',
        builder: (_, _) => const Scaffold(body: Center(child: Text('相册列表'))),
      ),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    // 与既存 album 测试同 idiom：逐帧 pump，避开本页常驻动画/周期计时器
    // 导致 pumpAndSettle 永不收敛（WidgetTester 默认 10s 超时）。
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('切底栏 tab 清选择态；再回相册点图直接进详情', (tester) async {
    await pumpShell(tester);
    expect(find.text('相册'), findsWidgets);
    enterSelection();
    await tester.pump();
    expect(find.text('已选 2 张'), findsOneWidget);

    // 底栏「分类」destination：切离相册分支即清。
    await tester.tap(find.text('分类'));
    await tester.pump();
    expectCleared('切离相册 tab 后选择态必须清零');

    // 回相册：已选条消失，点瓦片直接导航进详情而非切勾选。
    await tester.tap(find.widgetWithText(InkWell, '相册').first);
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.textContaining('已选'), findsNothing);
    final tiles = find.byType(PhotoImage);
    expect(tiles, findsWidgets);
    await tester.tap(tiles.first);
    await tester.pumpAndSettle();
    expect(find.byTooltip('移动到其他分类'), findsOneWidget,
        reason: '切走再回点图应直接进详情');
    expect(container.read(selectedIdsProvider), isEmpty,
        reason: '进详情不应偷偷恢复选择态');
  });

  testWidgets('详情纠正分类跨分支跳助手也清选择态', (tester) async {
    await pumpShell(tester);
    enterSelection();
    await tester.pump();

    // 生产详情页「纠正分类」直跳助手，不经底栏 _go（首轮漏网出口）。
    router.push('/photo/p1');
    await tester.pump();
    await tester.tap(find.byTooltip('移动到其他分类'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expectCleared('详情纠正分类跳助手后清掉相册选择态');
    expect(find.text('移动到其他分类'), findsNothing,
        reason: '详情跨分支跳转后详情页已退出');
    expect(container.read(prefilledPromptProvider), contains('当前在'),
        reason: '纠正分类预填提示仍按原逻辑保留');
  });

  testWidgets('相册内进详情再返回保留选择态（不清）', (tester) async {
    await pumpShell(tester);
    enterSelection();
    await tester.pump();

    // 选择态下点瓦片只切勾选；从详情页返回相册（分支内 push/pop）不清选择态。
    router.push('/photo/p1');
    await tester.pump();
    expect(find.byTooltip('移动到其他分类'), findsOneWidget);
    expect(container.read(selectionModeProvider), isTrue,
        reason: '相册内部导航不清选择态');
    expect(container.read(selectedIdsProvider), {'p1', 'p2'});

    router.pop();
    await tester.pump();
    expect(container.read(selectionModeProvider), isTrue,
        reason: '从详情返回相册仍保留选择态');
    expect(find.textContaining('已选'), findsWidgets);
  });

  testWidgets('旋转/尺寸变化不引入新的选择态清除（跟随现状）', (tester) async {
    await pumpShell(tester);
    enterSelection();
    await tester.pump();

    // 真实配置变化：只改屏幕尺寸触发 didUpdateWidget/MediaQuery 重建，
    // 不经过底栏 tab 或视图切换——选择态应原样保留（现状无旋转保留机制，
    // T6 也刻意不新增，故本测锁定「没有被新钩子误清」）。
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());
    await tester.pump();
    expect(container.read(selectionModeProvider), isTrue,
        reason: '尺寸变化不得清除选择态');
    expect(container.read(selectedIdsProvider), {'p1', 'p2'});
    expect(find.textContaining('已选'), findsWidgets);
  });

  testWidgets('选择中出确认卡不清卡（助手会话状态独立）', (tester) async {
    await pumpShell(tester);
    enterSelection();
    await tester.pump();

    // 助手会话里预置一张 pending 确认卡（真实 AssistantState/CardPhase）。
    // activeSessionId 非空使 bootstrap() 的异步恢复早退，夹具不会被覆盖。
    final card = ConfirmCard(
        const CleanupProposal(['p1', 'p2'], '测试理由'), CardPhase.pending);
    // 先写卡、后切 tab：确认卡必须在 clearAlbumSelection 执行时已存在于
    // AssistantState，才能真实断言清零逻辑不碰会话（原顺序属空转假绿）。
    final assistant = container.read(assistantControllerProvider.notifier);
    assistant.state = AssistantState(
      entries: [card],
      activeSessionId: 'bootstrap-guard',
    );
    await tester.tap(find.byKey(const Key('assistant_dock')));
    expectCleared('切助手 tab 清掉相册选择态');
    final cardAfter = container.read(assistantControllerProvider).entries.single;
    expect(cardAfter, same(card), reason: '切 tab 后的助手会话 state 仍持有原确认卡');
    expect((cardAfter as ConfirmCard).phase, CardPhase.pending,
        reason: '确认卡相位不受选择态清零影响');
  });

  testWidgets('切分组标签/网格粒度/瀑布版式清选择态', (tester) async {
    await pumpShell(tester);
    enterSelection();
    await tester.pump();

    // 相册页 AppBar 的分组标签：按事件 → 网格。
    final groupTabs = tester.widget<TextTabs<GroupBy>>(find.byType(TextTabs<GroupBy>));
    expect(groupTabs.selected, GroupBy.events);
    await tester.tap(find.text('网格'));
    await tester.pump();
    expectCleared('切「网格」分组视图后选择锚消失，选择态须清零');

    enterSelection();
    await tester.pump();
    // 网格页粒度标签：日 → 周。
    await tester.tap(find.text('周'));
    await tester.pump();
    expectCleared('切周视图后选择态须清零');

    enterSelection();
    await tester.pump();
    // 网格↔瀑布版式切换。
    await tester.tap(find.byTooltip('瀑布流'));
    await tester.pump();
    expectCleared('切瀑布版式后选择态须清零');

    enterSelection();
    await tester.pump();
    await tester.tap(find.byTooltip('等高网格'));
    await tester.pump();
    expectCleared('切回等高网格后选择态须清零');
  });

  // 显式残留态守卫（非可达用户路径）：布局钮只在非选择 AppBar 分支渲染
  //（album_page.dart:352），选择态下真用户看不到它。此处刻意不 pump，让点击落在
  // 切换前的旧帧按钮上，验证 clearAlbumSelection 即使被旧锚触发也安全清零。
  testWidgets('残留布局钮点击守卫：事件胶片↔网格切换清选择态', (tester) async {
    await pumpShell(tester);

    enterSelection();
    // 不 pump：按钮只存在于上帧（非选择分支）；本测锁的是残留态守卫而非用户路径。
    await tester.tap(find.byTooltip('切换到网格'));
    await tester.pump();
    expectCleared('事件切网格后选择态须清零');

    // 反向切换同样清零。
    enterSelection();
    await tester.tap(find.byTooltip('切换到胶片'));
    await tester.pump();
    expectCleared('事件切回胶片后选择态须清零');
  });

  testWidgets('相册横滑条「查看全部 →」出口清选择态', (tester) async {
    await pumpShell(tester);

    // 给真实 AlbumsStrip 供料：生产 provider 从 db.userAlbum 读，
    // 真实建一条相册并挂一张存活照片，「查看全部 →」才会渲染。
    final albumId = db.userAlbum.createAlbum('测试相册');
    db.userAlbum.addToAlbum(albumId, ['p1']);
    // pumpShell 首帧已把 provider 解析为空；建库后须 bump 版本触发重查。
    container.read(libraryVersionProvider.notifier).bump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('查看全部 →'), findsOneWidget,
        reason: '相册条须有数据才会渲染出口按钮');

    enterSelection();
    await tester.pump();

    // 复审探针复现路径：选择态下点顶部相册条出口（绕开底栏 _go 的分支内 push）。
    await tester.tap(find.text('查看全部 →'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expectCleared('经相册横滑条「查看全部 →」离开后选择态必须清零');
    expect(find.text('相册列表'), findsOneWidget,
        reason: '跳转目标 /albums 仍应正常入栈，清零不得吞掉导航');
  });

}
