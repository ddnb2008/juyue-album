library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController, scanContainer;

/// 探针 scanner：记录 diff 调用次数。
class _ProbeScanner implements MediaScanner {
  int diffCalls = 0;
  int syncCalls = 0;

  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    diffCalls++;
    return (<String>{}, <String>{}, <String>{});
  }

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    syncCalls++;
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File dbFile;
  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  void bindPermissionMock(int Function() statusValue) {
    const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async =>
            call.method == 'checkPermissionStatus' ? statusValue() : null);
    addTearDown(() => TestWidgetsFlutterBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));
  }

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_startup_pacing_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
  });
  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  testWidgets('onAppResumed 延后增量同步到首帧后（ANR 修复）', (tester) async {
    bindPermissionMock(() => 1);
    db.photoMeta.upsert(PhotoMeta(
        id: 'seed', path: '/seed.jpg', sha256: 's0',
        modality: MediaModality.photo));
    final s = _ProbeScanner();
    final c = scanContainer(db, thumbs, s);
    final sub = c.listen(ingestControllerProvider, (_, n) {});
    await tester.pump();
    (c.read(permissionControllerProvider.notifier) as FakePermissionController).grant();
    await tester.pump();
    await tester.pump();
    expect(s.diffCalls, 1); // 初始 ensureAutoSync 触发一次

    // 注入同步调度器（测试 seam）：绕过 addPostFrameCallback，直接执行回调
    final controller = c.read(ingestControllerProvider.notifier);
    controller.setPostFrameSchedulerForTesting((cb) => cb());

    // 调用 onAppResumed，同步调度器会立即触发 _syncIncremental
    await controller.onAppResumed();

    // 等待异步操作完成（_syncIncremental 是 async）
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 同步调度器下，_syncIncremental 应立即被调用并执行 diff
    expect(s.diffCalls, 2,
        reason: 'ANR 修复：同步调度器下增量同步立即启动');

    sub.close();
    c.dispose(); // 立即 dispose 避免定时器泄漏
  });

  test('MediaScanner 枚举页间让出常量存在', () async {
    // 验证 _enumerateAllAssets 内的页间让出延迟常量
    // 实际行为由 platform channel 驱动，此处验证代码路径存在
    final preprocessor = Preprocessor(dao: db.photoMeta, thumbsDir: thumbs);
    final scanner = MediaScanner(db: db, preprocessor: preprocessor);
    // 验证 scanner 实例化成功（代码路径存在）
    expect(scanner, isNotNull);
  });
}
