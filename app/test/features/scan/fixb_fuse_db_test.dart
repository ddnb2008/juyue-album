/// FIX 1 增量路径 + FIX 2 openAt 完整性门 + 到期清理日志。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show FakePermissionController, scanContainer;

/// 只实现差集/同步/墓碑三个被测面；其余方法 noSuchMethod 兜底。
class _MissingScanner implements MediaScanner {
  _MissingScanner(this.added, this.missing, this.db);
  final Set<String> added;
  final Set<String> missing;
  @override
  final AppDatabase db;
  int tombstoneCalls = 0;

  @override
  Future<(Set<String>, Set<String>, Set<String>)>
      diffAgainstStoreWithIds() async => (added, missing, added);

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async => 0;

  @override
  int tombstoneMissing(Iterable<String> ids) {
    tombstoneCalls++;
    return db.photoMeta.tombstoneMissing(ids);
  }

  // N2 契约（2026-11-13）：本夹具模拟「枚举完整但照片真缺失」——走 15%
  // 熔断路径，枚举本身可信，须显式声明（noSuchMethod 转发会触发
  // trusted=false 兜底、跳过墓碑/复活，熔断就永不触发了）。
  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// missing 集可跨轮切换的 fake（审计 243 后台说明清除链用）。
class _SwitchableScanner implements MediaScanner {
  _SwitchableScanner(this.db);
  @override
  final AppDatabase db;
  Set<String> missing = {};

  @override
  Future<(Set<String>, Set<String>, Set<String>)>
      diffAgainstStoreWithIds() async => (<String>{}, missing, <String>{});

  @override
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async => 0;

  @override
  int tombstoneMissing(Iterable<String> ids) =>
      db.photoMeta.tombstoneMissing(ids);

  // N2 契约（2026-11-13）：同 _MissingScanner——枚举完整可信，走熔断路径。
  @override
  bool enumerationTrustworthy(Iterable<String> seen) => true;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 造一个仍能被 sqlite 打开、但 quick_check(1) 明确报损坏的库：
/// 真库建满页后，把第 2 页整页覆成 0xA5（btree 页头失效）。
/// 4096 字节 0xFF 的垃圾文件不可用——它连 PRAGMA journal_mode 都直接抛
/// 「file is not a database」，verifyIntegrity:false 一样开不了（实测）。
File _corruptSqliteFile() {
  final dir = Directory.systemTemp.createTempSync('fixb_corrupt_');
  final f = File('${dir.path}${Platform.pathSeparator}album.db');
  final seed = sqlite3.open(f.path);
  seed.execute('PRAGMA journal_mode = WAL;');
  seed.execute('PRAGMA page_size = 4096;');
  seed.execute('CREATE TABLE t(x TEXT)');
  for (var i = 0; i < 100; i++) {
    seed.execute('INSERT INTO t VALUES (?)', ['x' * 3000]);
  }
  seed.close();
  final bytes = List<int>.from(f.readAsBytesSync());
  for (var i = 4096; i < 8192; i++) {
    bytes[i] = 0xA5;
  }
  f.writeAsBytesSync(bytes);
  return f;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Directory? tmpDir;
  late AppDatabase db;
  late Directory thumbs;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmpDir = Directory.systemTemp.createTempSync('fixb_ingest_db_');
    db = AppDatabase.openAt(File('${tmpDir!.path}${Platform.pathSeparator}a.db'));
    thumbs = Directory('${tmpDir!.path}/thumbs')..createSync();
  });
  tearDown(() { db.close(); tmpDir?.deleteSync(recursive: true); });

  test('增量熔断：只记 error 说明，相位保持 idle、不落墓碑', () async {
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }
    // store 只见 p0 → missing 9 张 > 15%，与全量路径同一熔断口径。
    final scanner = _MissingScanner(
        {'p0'}, {for (var i = 1; i < 10; i++) 'p$i'}, db);
    final c = scanContainer(db, thumbs, scanner);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(Duration.zero);
    // 权限 denied→granted 升档触发 ensureAutoSync → unawaited _syncIncremental。
    final permission =
        c.read(permissionControllerProvider.notifier) as FakePermissionController;
    permission.grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    final st = c.read(ingestControllerProvider);
    expect(st.error,
        '增量收录跳过删除检测：检测到大量照片缺失，可能是权限或系统相册服务异常。');
    expect(st.phase, isNot(IngestPhase.error),
        reason: '增量是后台旁路，不得把状态条染红');
    expect(scanner.tombstoneCalls, 0);
    expect(db.photoMeta.count(), 10);
  });

  // ── 审计 243/397（2026-11-13）：后台熔断说明的生命周期 ──────────────
  test('后台熔断说明在下一轮正常对账后清除（短命提示不永久残留）', () async {
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }
    final scanner = _SwitchableScanner(db);
    // 第 1 轮口径与上方既有熔断测试一致：store 只见 p0 → missing 9 张 > 15%。
    scanner.missing = {for (var i = 1; i < 10; i++) 'p$i'};
    final c = scanContainer(db, thumbs, scanner);
    addTearDown(c.dispose);
    final sub = c.listen(ingestControllerProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(Duration.zero);

    // 第 1 轮：missing 9 张 > 15% → 后台熔断说明落 error（相位仍 idle）。
    (c.read(permissionControllerProvider.notifier) as FakePermissionController)
        .grant();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(c.read(ingestControllerProvider).error, isNotNull,
        reason: '前置：熔断说明必须先落进 error 字段');
    expect(c.read(ingestControllerProvider).phase, isNot(IngestPhase.error));

    // 第 2 轮（回前台触发）：missing 清空 → 正常对账收尾清掉残留说明。
    // onAppResumed 实时查平台权限：mock 授予（枚举序 1=granted）。
    const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async =>
            call.method == 'checkPermissionStatus' ? 1 : null);
    addTearDown(() => TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));
    scanner.missing = {};
    // Inject synchronous scheduler to bypass post-frame delay
    c.read(ingestControllerProvider.notifier)
        .setPostFrameSchedulerForTesting((cb) => cb());
    await c.read(ingestControllerProvider.notifier).onAppResumed();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(c.read(ingestControllerProvider).error, isNull,
        reason: '243：正常对账收尾必须清掉上一轮的后台说明——'
            'copyWith 原本清不掉 error，曾永久残留「大量照片缺失」');
    expect(c.read(ingestControllerProvider).phase, isNot(IngestPhase.error));
  });

  test('quick_check(1) 发现损坏：开库抛 DatabaseOpenException（资料库损坏）', () {
    final f = _corruptSqliteFile();
    addTearDown(() => f.parent.deleteSync(recursive: true));
    expect(f.lengthSync(), greaterThan(8192));
    final raw = sqlite3.open(f.path);
    expect(raw.select('PRAGMA quick_check(1)').first.values.first,
        isNot('ok'));
    raw.close();

    expect(
      () => AppDatabase.openAt(f),
      throwsA(isA<DatabaseOpenException>()
          .having((e) => e.message, 'message', '资料库损坏')
          .having((e) => e.cause, 'cause', isA<StateError>())),
    );
  });

  test('verifyIntegrity:false 同一坏库仍可开（刻意造坏库的测试通道）', () {
    final f = _corruptSqliteFile();
    addTearDown(() => f.parent.deleteSync(recursive: true));
    final opened = AppDatabase.openAt(f, verifyIntegrity: false);
    addTearDown(opened.close);
    expect(opened.db.select('PRAGMA user_version').first.values.first,
        AppDatabase.schemaVersion);
  });

  test('purgeExpired 真删了行 → 开库日志写明张数与永久删除', () {
    db.close();
    final f = File('${tmpDir!.path}${Platform.pathSeparator}a.db');
    final seed = AppDatabase.openAt(f);
    seed.photoMeta.upsert(testPhotoMeta('p1'));
    seed.photoMeta.markDeleted(['p1']);
    // deleted_at 推到 30 天窗口之前（markDeleted 写的是当前时刻）。
    seed.db.execute(
      'UPDATE photo_meta SET deleted_at = ? WHERE id = ?',
      [DateTime.now().millisecondsSinceEpoch - 31 * 86400000, 'p1'],
    );
    seed.close();

    final logs = <String>[];
    final orig = debugPrint;
    debugPrint = (msg, {int? wrapWidth}) => logs.add(msg ?? '');
    final reopened = AppDatabase.openAt(f);
    debugPrint = orig; // 框架 invariant：测试体结束前还原
    addTearDown(reopened.close);
    expect(logs, contains('[album-db] 回收站到期清理 1 张（转为永久删除）'));
    expect(
      reopened.db
          .select('SELECT deleted FROM photo_meta WHERE id = ?', ['p1'])
          .first
          .values
          .first,
      2,
    );
    db = AppDatabase.openAt(File('${tmpDir!.path}${Platform.pathSeparator}a.db'));
  });
}
