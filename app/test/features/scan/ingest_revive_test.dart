/// 墓碑复活测试（Task 7）。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../helpers/ui_kit.dart' show scanContainer;

/// 权限可控 fake。
/// 可定制 store id 集合的 fake scanner。
class _FakeScanner implements MediaScanner {
  _FakeScanner(this._storeIds);

  final Set<String> _storeIds;
  int reviveCalls = 0;
  int tombstoneCalls = 0;

  // 验收 M4：完整枚举夹具显式实现可信度契约，缺方法不得再默认可信。
  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    final dbIds = db.photoMeta.allIds();
    return (_storeIds.difference(dbIds), dbIds.difference(_storeIds), _storeIds);
  }

  @override
  int reviveMissing(Iterable<String> ids) {
    reviveCalls++;
    return db.photoMeta.revive(ids);
  }

  @override
  int tombstoneMissing(Iterable<String> ids) {
    tombstoneCalls++;
    return db.photoMeta.tombstoneMissing(ids);
  }

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async => 0;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  late AppDatabase db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File dbFile;
  late AppDatabase db;
  late Directory thumbs;
  Directory? tmpDir;

  // E1（2026-11-26）：SP 内存 mock 先于任何控制器构造——scanContainer 自身不装 mock，
  // 无 mock 时引擎晚到的 MissingPluginException 会落进已结束的用例（全量负载下假红）。
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ingest_revive_test');
    dbFile = File('${tmpDir!.path}/a.db');
    db = AppDatabase.openAt(dbFile);
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
    // onAppResumed 实时查平台权限（不再信任 provider 缓存）：mock 授予，
    // 让本文件的用例走同步路径（PermissionStatus 枚举序 1=granted）。
    const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async =>
            call.method == 'checkPermissionStatus' ? 1 : null);
  });

  tearDown(() {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            null);
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('store 中有 id，DB 中 deleted=2 → _syncIncremental 后 deleted=0', () async {
    // 准备：DB 中有 deleted=2 墓碑
    db.photoMeta.upsert(PhotoMeta(id: 'x', path: '/x.jpg', sha256: 'sx',
        modality: MediaModality.photo));
    db.photoMeta.setFavorite('x', true);
    db.photoMeta.tombstoneMissing(['x']);
    expect(db.photoMeta.findById('x')!.deleted, isTrue);
    expect(db.photoMeta.tombstonedIds(), contains('x'));

    // store 中该 id 存在
    final s = _FakeScanner({'x', 'other'});
    s.db = db;
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);

    // Inject synchronous scheduler to bypass post-frame delay
    c.read(ingestControllerProvider.notifier)
        .setPostFrameSchedulerForTesting((cb) => cb());

    // 触发增量同步
    await c.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // 验证：revive 被调，deleted=0
    expect(s.reviveCalls, 1);
    final m = db.photoMeta.findById('x')!;
    expect(m.deleted, isFalse);
    expect(m.isFavorite, isTrue); // 收藏状态保留
    expect(db.photoMeta.tombstonedIds(), isEmpty);
  });

  test('deleted=1 不复活（WHERE deleted=2 守卫）', () async {
    // 准备：DB 中有 deleted=1（回收站）
    db.photoMeta.upsert(PhotoMeta(id: 'soft', path: '/soft.jpg', sha256: 'ss',
        modality: MediaModality.photo));
    db.photoMeta.markDeleted(['soft']);
    expect(db.photoMeta.findById('soft')!.deleted, isTrue);

    // store 中该 id 存在
    final s = _FakeScanner({'soft', 'other'});
    s.db = db;
    final c = scanContainer(db, thumbs, s, permission: PermissionState.granted);
    addTearDown(c.dispose);

    await c.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // 验证：revive 未被调（tombstonedIds 不含 deleted=1）
    expect(s.reviveCalls, 0);
    expect(db.photoMeta.findById('soft')!.deleted, isTrue);
  });

  test('复活量超墓碑总量 50% → 跳过并警告', () async {
    // 准备：2 个墓碑
    db.photoMeta.upsert(PhotoMeta(id: 't1', path: '/t1.jpg', sha256: 's1',
        modality: MediaModality.photo));
    db.photoMeta.upsert(PhotoMeta(id: 't2', path: '/t2.jpg', sha256: 's2',
        modality: MediaModality.photo));
    db.photoMeta.tombstoneMissing(['t1', 't2']);

    // store 中仅 t1 存在（1/2 = 50%，不超 50% 阈值）
    final s1 = _FakeScanner({'t1', 'other'});
    s1.db = db;
    final c1 = scanContainer(db, thumbs, s1, permission: PermissionState.granted);
    addTearDown(c1.dispose);
    c1.read(ingestControllerProvider.notifier)
        .setPostFrameSchedulerForTesting((cb) => cb());
    await c1.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(s1.reviveCalls, 1); // 正常复活

    // 新 scenario：store 中有 t1/t2 两个墓碑 id（2/2 = 100%，超 50% 阈值）
    final s2 = _FakeScanner({'t1', 't2', 'other'});
    s2.db = db;
    final c2 = scanContainer(db, thumbs, s2, permission: PermissionState.granted);
    addTearDown(c2.dispose);
    c2.read(ingestControllerProvider.notifier)
        .setPostFrameSchedulerForTesting((cb) => cb());
    // 重置墓碑状态
    db.photoMeta.tombstoneMissing(['t1', 't2']);
    await c2.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(s2.reviveCalls, 0); // 超阈值，跳过复活
  });
}