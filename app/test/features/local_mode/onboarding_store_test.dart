/// OnboardingStore 持久化回归：空态/三态写入/读失败 fail-open/写失败不抛。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/local_mode/onboarding_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const prefsChannel = MethodChannel('plugins.flutter.io/shared_preferences');
  final store = OnboardingStore();

  void mockPrefs({bool throwOnRead = false, bool throwOnWrite = false}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(prefsChannel, (call) async {
      if (call.method.startsWith('get') && throwOnRead) {
        throw PlatformException(code: 'READ_FAILED');
      }
      if (call.method.startsWith('set') && throwOnWrite) {
        throw PlatformException(code: 'WRITE_FAILED');
      }
      if (call.method.startsWith('get')) return <String, Object>{};
      return true;
    });
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(prefsChannel, null);
    SharedPreferences.setMockInitialValues({});
  });

  test('全新安装（无键）→ hasDoneOnboarding 返回 false', () async {
    expect(await store.hasDoneOnboarding(), isFalse);
    expect(await store.load(), isNull);
  });

  test("写入 'cloud' → 回读 cloud 且视为已完成", () async {
    await store.set('cloud');
    expect(await store.load(), 'cloud');
    expect(await store.hasDoneOnboarding(), isTrue);
  });

  test("写入 'skip' → 视为已完成（默认云端，不重弹）", () async {
    await store.set('skip');
    expect(await store.load(), 'skip');
    expect(await store.hasDoneOnboarding(), isTrue);
  });

  test("写入 'local' 与空串 → 本地档完成，空串视为未完成", () async {
    await store.set('local');
    expect(await store.load(), 'local');
    await store.set('');
    expect(await store.hasDoneOnboarding(), isFalse);
  });

  test('prefs 读抛错 → hasDoneOnboarding 为 false 且不抛', () async {
    SharedPreferences.resetStatic();
    mockPrefs(throwOnRead: true);
    expect(await store.hasDoneOnboarding(), isFalse);
    expect(await store.load(), isNull);
  });

  test('prefs 写抛错 → 不重抛（本次仍放行）', () async {
    SharedPreferences.resetStatic();
    mockPrefs(throwOnWrite: true);
    await expectLater(store.set('cloud'), completes);
    // 写失败被吞掉即达到 fail-open 契约；进程内缓存仍可能保留值，
    // 下次冷启重新读盘会再试，不阻塞本次导航。
  });

  test('SP 双向全死（2026-11-14 真机场景）→ 标记文件兜底完成引导', () async {
    // 真机 release 首装：SP 通道写抛错（v1 症状）且路由重读拿不到完成
    // 标记（v2 症状=「点开始使用无反应」）。标记文件兜底后两症皆消。
    final dir = await Directory.systemTemp.createTemp('onb_marker');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fileStore = OnboardingStore(supportDir: () async => dir);

    // SP 写死 → 完成标记落标记文件，不重抛。
    SharedPreferences.resetStatic();
    mockPrefs(throwOnWrite: true, throwOnRead: true);
    await expectLater(fileStore.set('cloud'), completes);

    // SP 读死 → load 从标记文件取回：redirect 判「已完成」不再弹回。
    expect(await fileStore.load(), 'cloud');
    expect(await fileStore.hasDoneOnboarding(), isTrue);
  });

  test('SP 健康→双写同值；SP 冷启丢键→文件兜底仍返回', () async {
    final dir = await Directory.systemTemp.createTemp('onb_marker2');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fileStore = OnboardingStore(supportDir: () async => dir);

    await fileStore.set('skip');
    // 文件面同值（SP 写成功也恒写文件=权威兜底面）。
    expect(
      File('${dir.path}/onboarding_done.marker').readAsStringSync(),
      'skip',
    );

    // SP 键丢失（模拟冷启读不到）→ 文件兜底返回原值。
    SharedPreferences.setMockInitialValues({});
    SharedPreferences.resetStatic();
    expect(await fileStore.load(), 'skip');
  });
}
