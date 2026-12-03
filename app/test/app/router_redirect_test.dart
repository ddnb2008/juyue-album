import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/app/router.dart' show router, onboardingRedirect, legacyUserChecker, resetLegacyUserCache;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/local_mode/onboarding_store.dart';

/// Router redirect 回归测试：首启引导页路由 + 老用户兼容。
///
/// 测试场景：
/// 1. 全新安装（无键 + 新用户）→ 重定向到 /onboarding
/// 2. 已完成引导（key='cloud'）→ 直接放行到 /
/// 3. 老用户（无键 + DB 有行）→ 写 'legacy' 并放行到 /
/// 4. 手动访问 /onboarding 但已完成引导 → 重定向到 /
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final store = OnboardingStore();
  final productionLegacyUserChecker = legacyUserChecker;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    resetLegacyUserCache();
    // 8b94207 双持久化后，生产 OnboardingStore 的 set/load 会走真实
    // path_provider 通道；widget 测试 fake_async 下未 mock 的通道永不
    // 完成（redirect 挂死、导航断言失配）→ 注入假应用支持目录。
    final tempDir =
        await Directory.systemTemp.createTemp('router_redirect_test_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => tempDir.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
  });

  tearDown(() {
    SharedPreferences.setMockInitialValues({});
    resetLegacyUserCache();
  });

  /// 构建两路由占位页面：本组只验生产 [onboardingRedirect] 回调，
  /// 不声称覆盖生产 router 的完整路由表。生产 redirect 接线在下方
  /// F14 测试里按生产 router 配置对象断言。
  Widget buildTestApp({String initialLocation = '/'}) {
    final testRouter = GoRouter(
      initialLocation: initialLocation,
      redirect: onboardingRedirect,
      routes: [
        GoRoute(
          path: '/onboarding',
          builder: (context, state) => const Scaffold(body: Text('引导页占位')),
        ),
        GoRoute(
          path: '/',
          builder: (context, state) => const Scaffold(body: Text('主页占位')),
        ),
      ],
    );
    return MaterialApp.router(routerConfig: testRouter);
  }

  test('F14：生产 router 配置对象接的就是被测回调', () {
    expect(identical(router.configuration.topRedirect, onboardingRedirect), isTrue,
        reason: '生产 router 顶层 redirect 必须是本组被测回调');
    expect(router.configuration.routes.length, greaterThan(2),
        reason: '生产路由表比本组两条占位路由更完整');
  });

  testWidgets('RED: 全新安装（无键 + 新用户）→ 重定向到 /onboarding',
      (tester) async {
    legacyUserChecker = () async => false;

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    expect(find.text('引导页占位'), findsOneWidget);
    expect(find.text('主页占位'), findsNothing);
    expect(await store.hasDoneOnboarding(), isFalse);
  });

  testWidgets("已完成引导（key='cloud'）→ 直接放行到 /", (tester) async {
    await store.set('cloud');
    legacyUserChecker = () async => false;

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    expect(find.text('主页占位'), findsOneWidget);
    expect(find.text('引导页占位'), findsNothing);
    expect(await store.load(), 'cloud');
  });

  testWidgets("老用户（无键 + DB 有行）→ 写 'legacy' 并放行到 /",
      (tester) async {
    legacyUserChecker = () async => true;

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    expect(find.text('主页占位'), findsOneWidget);
    expect(find.text('引导页占位'), findsNothing);
    expect(await store.load(), 'legacy');
  });

  test('F13：整库仅剩软删行仍是老用户，首启引导不再出现', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final tempDir = await Directory.systemTemp.createTemp('router_legacy_test_');
    legacyUserChecker = productionLegacyUserChecker;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => tempDir.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      legacyUserChecker = productionLegacyUserChecker;
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    // setUp 前保存的生产默认检测器，恢复后走真实 DB 查库。
    final db = AppDatabase.openAt(File('${tempDir.path}/album.db'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'deleted_only',
        path: '/deleted_only.jpg',
        sha256: 'deleted_only',
        modality: MediaModality.photo));
    db.db.execute("UPDATE photo_meta SET deleted = 1, deleted_at = 1 "
        "WHERE id = 'deleted_only'");
    expect(db.photoMeta.count(), 0);
    expect(db.photoMeta.count(includeDeleted: true), 1);
    db.close();

    // 直接调生产老用户检测：避开占位路由的 pumpAndSettle 等待，也避免
    // 与测试持有的 DB 句柄并发打开同一个 WAL 库。
    expect(await productionLegacyUserChecker(), isTrue,
        reason: '软删行也必须算老用户，首启引导不得重新出现');
    final source = File('lib/app/router.dart').readAsStringSync();
    expect(source, contains('Future<bool> Function() legacyUserChecker = _defaultLegacyUserCheck'),
        reason: '生产 redirect 必须接默认老用户检测');
    expect(source, contains('final isLegacy = await legacyUserChecker()'),
        reason: 'onboardingRedirect 必须消费老用户检测');
  });

  testWidgets('手动访问 /onboarding 但已完成引导 → 重定向到 /',
      (tester) async {
    await store.set('skip');
    legacyUserChecker = () async => false;

    await tester.pumpWidget(buildTestApp(initialLocation: '/onboarding'));
    await tester.pumpAndSettle();

    expect(find.text('主页占位'), findsOneWidget);
    expect(find.text('引导页占位'), findsNothing);
  });
}
