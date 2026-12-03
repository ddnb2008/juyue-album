/// FIX 1（MAJOR-5）：熔断后的「扫描完成」是假象。真身 fullScan + 真身
/// IngestController.startFullScan 各锁一条，附回归护栏与负对照（见报告）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';
import '../../helpers/ui_kit.dart' show scanContainer;

/// 与 mass_removal_fuse_test 同款：只换资产源，熔断/落库链全走真实现。
/// 平台通道缺席使 process 计入 skipped，正好是「枚举到 id 但读不出内容」形态。
class _FakeSourceScanner extends MediaScanner {
  factory _FakeSourceScanner(AppDatabase db, List<AssetEntity> assets) =>
      _FakeSourceScanner._(
        db: db,
        preprocessor: Preprocessor(dao: db.photoMeta, thumbsDir: _thumbs),
        assets: assets,
      );

  _FakeSourceScanner._({
    required super.db,
    required super.preprocessor,
    required this.assets,
  });

  static final Directory _thumbs =
      Directory.systemTemp.createTempSync('fixb_fuse_thumbs')
        ..createSync(recursive: true);

  final List<AssetEntity> assets;

  /// S8 回归：置为非空后 fullScan 直接抛，模拟扫描中途异常。
  Object? throwOnScan;

  @override
  Future<List<AssetEntity>> fetchAllAssets() async => assets;

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    final e = throwOnScan;
    if (e != null) throw e;
    return super.fullScan(
      onProgress: onProgress,
      onPageCommit: onPageCommit,
      isCancelled: isCancelled,
      forceAbsent: forceAbsent,
    );
  }
}

AssetEntity _asset(String id) =>
    AssetEntity(id: id, typeInt: 1, width: 1, height: 1);

/// 10 张活照片只见 1 张 → 缺席 9 张 >15%，必走熔断。
(AppDatabase, _FakeSourceScanner) _fusedFixture() {
  final db = tempDb();
  for (var i = 0; i < 10; i++) {
    db.photoMeta.upsert(testPhotoMeta('p$i'));
  }
  return (db, _FakeSourceScanner(db, [_asset('p0')]));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('fullScan 熔断：fused=true、removed=0', () async {
    final (db, scanner) = _fusedFixture();
    final result = await scanner.fullScan();
    expect(result.fused, isTrue);
    expect(result.removed, 0);
    expect(db.photoMeta.count(), 10);
  });

  test('控制器把熔断落为 error 与中文说明（不再谎报完成）', () async {
    final (db, scanner) = _fusedFixture();
    final thumbs = Directory('${db.file.parent.path}/thumbs')..createSync();
    final c = scanContainer(db, thumbs, scanner);
    addTearDown(c.dispose);
    await c.read(ingestControllerProvider.notifier).startFullScan();

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.error);
    // S7（2026-11-10）→ 对抗复审 F1/m-2（2026-11-10）：控制器只产出一句
    // 可在单行内读完的结论；三因全文归对话框。断言必须能区分新旧文案：
    // 旧 114 字全文也含「已暂停对账以免误删」子串，所以用长度上界 + 禁止
    // 出现三因关键词来锁定「短结论」契约（回退成旧长文即红）。
    expect(st.error, contains('9 张照片在本机相册中已不存在'));
    expect(st.error, isNot(contains('\n')), reason: '条内文案必须单行可读');
    expect(st.error!.length, lessThan(40),
        reason: '控制器不得再产出长指引（旧全文 114 字），全文归对话框');
    expect(st.error, isNot(contains('系统相册删除')));
    expect(st.error, isNot(contains('存储权限')));
    expect(st.error, isNot(contains('系统相册服务异常')));
    expect(st.lastResult?.fused, isTrue);
  });

  test('未熔断：fused=false、控制器仍 done（回归护栏）', () async {
    final db = tempDb();
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(testPhotoMeta('p$i'));
    }
    // 10 张活照片枚举到 9 张：缺席 1 张 ≤15%，正常删 1 张。
    final scanner = _FakeSourceScanner(
        db, [for (var i = 1; i < 10; i++) _asset('p$i')]);
    final result = await scanner.fullScan();
    expect(result.fused, isFalse);
    expect(result.removed, 1);

    // 二次扫描沿用同一不熔断的 9 张枚举集（缺席仍为 1 张 ≤15%）。
    final thumbs = Directory('${db.file.parent.path}/thumbs')..createSync();
    final c = scanContainer(db, thumbs, scanner);
    addTearDown(c.dispose);
    await c.read(ingestControllerProvider.notifier).startFullScan();

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.done);
    expect(st.lastResult?.fused, isFalse);
  });

  test('S7 出口：forceAbsent=true 绕过熔断，缺席行照常落软删', () async {
    // 用户确认「这些照片确实删了」后的唯一出口。负控：同 fixture 不带
    // forceAbsent 时熔断 fired（上面两条已锁），带上则 removed=9 且不熔断。
    final (db, scanner) = _fusedFixture();
    final result = await scanner.fullScan(forceAbsent: true);
    expect(result.fused, isFalse, reason: '用户已确认，熔断不得再挡');
    expect(result.removed, 9, reason: '9 张缺席行全部软删');

    final live = db.photoMeta.listAll();
    expect(live.length, 1, reason: '只剩枚举到的 p0');
    expect(live.single.id, 'p0');
  });

  test('S8：扫描中途抛异常时清掉上一轮 lastResult（钮不错配）', () async {
    // 状态条按 (failed && lastResult.fused) 决定出不出「确认已删除」钮。
    // 若异常路径保留上一轮的 fused lastResult，无关报错旁边会挂一个
    // 语义完全不符的熔断出口钮。
    final (db, scanner) = _fusedFixture();
    final thumbs = Directory('${db.file.parent.path}/thumbs')..createSync();
    final c = scanContainer(db, thumbs, scanner);
    addTearDown(c.dispose);
    // 第一轮：真熔断，落 fused lastResult。
    await c.read(ingestControllerProvider.notifier).startFullScan();
    expect(c.read(ingestControllerProvider).lastResult?.fused, isTrue);

    // 第二轮：中途抛异常。lastResult 必须被清空。
    scanner.throwOnScan = StateError('模拟扫描中途崩溃');
    await c.read(ingestControllerProvider.notifier).startFullScan();

    final st = c.read(ingestControllerProvider);
    expect(st.phase, IngestPhase.error);
    expect(st.error, contains('内部错误，请重试')); // #92 脱敏后 error 为短中文提示（原始异常只落 debugPrint）
    expect(st.lastResult, isNull,
        reason: 'S8：异常路径必须清 lastResult，否则「确认已删除」钮错配到无关报错');
  });
}
