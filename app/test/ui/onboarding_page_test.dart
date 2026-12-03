/// 首启引导页 widget 回归：两卡单选、三态落库、缺件对话框两分支、文案动态化。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/app/router.dart' show onboardingRedirect, legacyUserChecker;
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/onboarding_store.dart';
import 'package:juyue_album/features/settings/model_manage_page.dart'
    show formatModelBytes;
import 'package:juyue_album/ui/pages/onboarding_page.dart';

/// 默认档位落盘探针（每个用例 setUp 清空）。
final List<ActiveMode> modeWrites = <ActiveMode>[];

Future<void> _recordMode(ActiveMode mode) async => modeWrites.add(mode);

/// #33 测试注入：档位落盘恒失败（模拟缺件 StateError / 存储 IO 异常）。
Future<void> _throwingMode(ActiveMode mode) async =>
    throw StateError('缺件注入测试');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final store = OnboardingStore();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    modeWrites.clear();
    // 8b94207 双持久化后，生产 OnboardingStore 的 set/load 会走真实
    // path_provider 通道；widget 测试 fake_async 下未 mock 的通道永不
    // 完成（onPressed 挂在标记文件写入上、导航永不触发）→ 注入假
    // 应用支持目录。每用例独立目录，标记文件不跨用例泄漏。
    final tempDir =
        await Directory.systemTemp.createTemp('onboarding_page_test_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => tempDir.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
  });

  GoRouter makeRouter({
    List<String> missing = const [],
    Future<void> Function(ActiveMode) setActiveMode = _recordMode,
  }) =>
      GoRouter(
        initialLocation: '/onboarding',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: Text('主页')),
          ),
          GoRoute(
            path: '/onboarding',
            builder: (_, _) => OnboardingPage(
              missingNames: () async => missing,
              setActiveMode: setActiveMode,
              store: store,
            ),
          ),
          GoRoute(
            path: '/settings/models',
            builder: (_, _) => const Scaffold(body: Text('模型管理')),
          ),
        ],
      );

  Future<void> pumpPage(WidgetTester tester, GoRouter router) async {
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
  }

  testWidgets('初始态：两张卡、两个按钮、Radio 默认选中云端', (tester) async {
    await pumpPage(tester, makeRouter());

    expect(find.text('掬月'), findsOneWidget);
    expect(find.text('让 AI 替你收藏人间'), findsOneWidget);
    expect(find.text('欢迎使用'), findsNothing);
    expect(find.text('选择整理模式'), findsOneWidget);
    expect(find.byType(Card), findsNWidgets(2));
    expect(find.text('云端智能档（推荐）'), findsOneWidget);
    expect(find.text('本地离线档'), findsOneWidget);
    // #59：跳过=暂用云端档落库且不再回本页，文案必须如实披露（锁死措辞）。
    expect(find.text('稍后设置，先用云端档'), findsOneWidget);
    expect(find.text('稍后设置'), findsNothing);
    expect(find.text('开始使用'), findsOneWidget);
    expect(find.byType(RadioGroup<String>), findsOneWidget);
    expect(
      tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>)).groupValue,
      'cloud',
    );
    expect(find.byType(Radio<String>), findsNWidgets(2));
  });

  testWidgets('点本地卡 → 单选切到本地；点回云端卡 → 切回云端', (tester) async {
    await pumpPage(tester, makeRouter());

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>)).groupValue,
      'local',
    );

    await tester.tap(find.text('云端智能档（推荐）'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>)).groupValue,
      'cloud',
    );
  });

  testWidgets('云端档：写 cloud、落云端档、导航主页', (tester) async {
    await pumpPage(tester, makeRouter());

    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(await store.load(), 'cloud');
    expect(modeWrites, [ActiveMode.cloud]);
    expect(find.text('主页'), findsOneWidget);
  });

  testWidgets('本地档模型齐全：写 local、落本地档、导航主页', (tester) async {
    await pumpPage(tester, makeRouter(missing: const []));

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(await store.load(), 'local');
    expect(modeWrites, [ActiveMode.local]);
    expect(find.text('主页'), findsOneWidget);
  });

  testWidgets('本地档缺件：前往下载写完成标记（不切档）并直达模型管理页',
      (tester) async {
    await pumpPage(tester, makeRouter(missing: const ['a.onnx']));

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('需要先下载模型'), findsOneWidget);
    // 披露行（#16 配套）：下载分支只落完成标记不切档（缺件时
    // setActiveMode(local) 会抛），档位此刻仍是云端——对话框必须明说
    // 「下载完成前暂用云端档」，否则用户以为选了本地就已离线。
    expect(find.textContaining('暂用云端档'), findsOneWidget);
    // 对话框阶段仍未写键（完成标记只在「前往下载」分支落）。
    expect(await store.load(), isNull);
    expect(modeWrites, isEmpty);

    await tester.tap(find.text('前往下载'));
    await tester.pumpAndSettle();

    // #16：下载分支必须先落完成标记再跳转，否则生产 redirect 会把
    // /settings/models 弹回 /onboarding（死路由）。档位本身不写——
    // 模型未下载齐时 setActiveMode(local) 会抛，等用户下载后在设置切换。
    expect(find.text('模型管理'), findsOneWidget);
    expect(await store.load(), 'local');
    expect(modeWrites, isEmpty);
  });

  testWidgets('缺件对话框取消：留在引导页，不写键不切档', (tester) async {
    await pumpPage(tester, makeRouter(missing: const ['a.onnx']));

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('选择整理模式'), findsOneWidget);
    expect(await store.load(), isNull);
    expect(modeWrites, isEmpty);
  });

  testWidgets('稍后设置：如实披露暂用云端档，写 skip、落云端档、导航主页',
      (tester) async {
    await pumpPage(tester, makeRouter());

    await tester.tap(find.text('稍后设置，先用云端档'));
    await tester.pumpAndSettle();

    expect(await store.load(), 'skip');
    expect(modeWrites, [ActiveMode.cloud]);
    expect(find.text('主页'), findsOneWidget);
  });

  testWidgets('#16：生产 redirect 下「前往下载」直达模型管理页，不被弹回引导页',
      (tester) async {
    // 旧实现（naked router 无 redirect）只证裸导航可达；本用例挂生产
    // onboardingRedirect 复现真机死路由：未写完成标记时任意目标都被
    // 重写回 /onboarding。修复前本用例红（落在引导页），修复后绿。
    legacyUserChecker = () async => false;
    final router = GoRouter(
      initialLocation: '/onboarding',
      redirect: onboardingRedirect,
      routes: [
        GoRoute(
          path: '/onboarding',
          builder: (_, _) => OnboardingPage(
            missingNames: () async => const ['a.onnx'],
            setActiveMode: _recordMode,
            store: store,
          ),
        ),
        GoRoute(
          path: '/settings/models',
          builder: (_, _) => const Scaffold(body: Text('模型管理')),
        ),
      ],
    );
    await pumpPage(tester, router);

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('前往下载'));
    await tester.pumpAndSettle();

    expect(find.text('模型管理'), findsOneWidget);
    expect(find.text('选择整理模式'), findsNothing);
    expect(await store.load(), 'local');
  });

  testWidgets('#33：本地档落档失败→不写完成标记、留在引导页并中文提示',
      (tester) async {
    // 旧顺序 store.set('local') 在 setActiveMode 之前：档位抛错时完成
    // 标记已落库，引导页永不复现、档位回落云端默认=静默隐私反转。
    // 新顺序先档位后完成标记：失败即两者皆不落，就地提示可重试。
    await pumpPage(tester, makeRouter(
      missing: const [],
      setActiveMode: _throwingMode,
    ));

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(await store.load(), isNull);
    expect(modeWrites, isEmpty);
    expect(find.text('选择整理模式'), findsOneWidget);
    expect(find.text('设置未完成，请重试'), findsOneWidget);
    expect(find.text('主页'), findsNothing);
  });

  testWidgets('云端档写入失败→按默认云端档兜底放行，仍落完成标记并导航',
      (tester) async {
    // 2026-11-14 真机 release 首装手测：setActiveMode(cloud)（SP 写入）
    // 抛错曾把云端/稍后设置两键全堵死在引导页。云端=全 App 默认档
    // （active_mode 键缺省即云端，current/displayCurrent 同源），该写入
    // 失败无功能后果——必须放行；本地档失败仍按 #33 阻塞（上一用例锁）。
    await pumpPage(tester, makeRouter(
      missing: const [],
      setActiveMode: _throwingMode,
    ));

    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(await store.load(), 'cloud');
    expect(modeWrites, isEmpty); // 档位写入确实失败过
    expect(find.text('主页'), findsOneWidget);
    expect(find.text('设置未完成，请重试'), findsNothing);
  });

  testWidgets('#33：缺件清单读取抛错→不写任何键、留在本页并中文提示',
      (tester) async {
    // missingNames()（支持目录不可解析等）抛错旧实现直接裸奔出
    // onPressed（未处理异步异常）；新实现就地提示，留在本页。
    final router = GoRouter(
      initialLocation: '/onboarding',
      routes: [
        GoRoute(
          path: '/onboarding',
          builder: (_, _) => OnboardingPage(
            missingNames: () async => throw StateError('目录不可解析注入'),
            setActiveMode: _recordMode,
            store: store,
          ),
        ),
      ],
    );
    await pumpPage(tester, router);

    await tester.tap(find.text('本地离线档'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    expect(await store.load(), isNull);
    expect(modeWrites, isEmpty);
    expect(find.text('选择整理模式'), findsOneWidget);
    expect(find.text('设置未完成，请重试'), findsOneWidget);
  });

  testWidgets('文案：清单派生体积 + 无误导措辞', (tester) async {
    final size = formatModelBytes(totalBytesFor(ModelGroup.egg2));
    await pumpPage(tester, makeRouter());

    expect(find.textContaining('上传压缩后的中等尺寸照片'), findsOneWidget);
    expect(find.textContaining('需要网络连接'), findsOneWidget);
    expect(find.textContaining('下载约 $size 模型'), findsOneWidget);
    expect(find.textContaining('下载后无需网络连接'), findsOneWidget);
    expect(find.textContaining('原图'), findsNothing);
    expect(find.textContaining('全部照片'), findsNothing);
    expect(find.textContaining('60MB'), findsNothing);
  });
}

