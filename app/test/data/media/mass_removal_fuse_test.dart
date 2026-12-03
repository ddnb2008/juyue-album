import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';

import '../../helpers/db_kit.dart';

/// E04 全量扫描批量墓碑熔断：枚举故障（权限被撤/MediaStore 退化）时
/// seen 剧烈缩水，旧实现直接 markAbsent 会把整库活照片误落 deleted=2
/// 墓碑（不进回收站、不可恢复）。本组锁：纯函数口径 + 真身 fullScan 回归。

/// 真身 MediaScanner 只换资产源（fetchAllAssets 本为 @visibleForTesting
/// 探针缝）：返回 [assets]，其余（页循环/并发/落库/熔断）全走真实现。
/// 资产处理在测试环境撞平台通道 → MissingPluginException → 被真身
/// catch 计入 skipped——正是「枚举到 id 但内容读不出」的生产形态。
class _FakeSourceScanner extends MediaScanner {
  factory _FakeSourceScanner(
      {required AppDatabase db, required List<AssetEntity> assets}) {
    return _FakeSourceScanner._(
      db: db,
      preprocessor:
          Preprocessor(dao: db.photoMeta, thumbsDir: _thumbsDir),
      assets: assets,
    );
  }

  _FakeSourceScanner._({
    required super.db,
    required super.preprocessor,
    required this.assets,
  });

  /// 缩略图目录（Preprocessor 构造要求存在；测试不写任何缩略图文件）。
  static final Directory _thumbsDir =
      Directory.systemTemp.createTempSync('mass_fuse_thumbs')
        ..createSync(recursive: true);

  final List<AssetEntity> assets;

  @override
  Future<List<AssetEntity>> fetchAllAssets() async => assets;
}

AssetEntity _asset(String id) =>
    AssetEntity(id: id, typeInt: 1, width: 1, height: 1);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('shouldFuseMassRemoval 纯函数口径', () {
    test('removedCount == 0 → 不熔断（无事可防）', () {
      expect(shouldFuseMassRemoval(liveCount: 100, removedCount: 0), isFalse);
    });

    test('liveCount == 0 → 熔断（无从判断 → 保守不改）', () {
      expect(shouldFuseMassRemoval(liveCount: 0, removedCount: 1), isTrue);
    });

    test('恰好 15% → 不熔断（边界：> 非 >=，与增量路径同口径）', () {
      expect(shouldFuseMassRemoval(liveCount: 100, removedCount: 15), isFalse);
    });

    test('16% → 熔断', () {
      expect(shouldFuseMassRemoval(liveCount: 100, removedCount: 16), isTrue);
    });
  });

  group('fullScan 真身回归（临时库 + fake 资产源）', () {
    test('枚举故障：10 张活照片只枚举到 1 张 → removed==0 且库仍 10 张', () async {
      final db = tempDb();
      for (var i = 0; i < 10; i++) {
        db.photoMeta.upsert(testPhotoMeta('p$i'));
      }
      final scanner =
          _FakeSourceScanner(db: db, assets: [_asset('p0')]);

      final r = await scanner.fullScan();

      // 熔断生效：缺席 9 张 > 15% → 整轮不改，无墓碑落库。
      expect(r.removed, 0);
      expect(db.photoMeta.count(), 10);
    });

    test('正常减量：10 张活照片 1 张真缺席 → removed==1（熔断不禁绝合法移除）', () async {
      final db = tempDb();
      for (var i = 0; i < 10; i++) {
        db.photoMeta.upsert(testPhotoMeta('p$i'));
      }
      // 枚举到 9 张（p0 缺席）：缺席 1 张 ≤ 15% → 正常落墓碑。
      final scanner = _FakeSourceScanner(
          db: db,
          assets: [for (var i = 1; i < 10; i++) _asset('p$i')]);

      final r = await scanner.fullScan();

      expect(r.removed, 1);
      expect(db.photoMeta.count(), 9);
      // p0 落墓碑（deleted=2 计入全表）且其余 9 张仍活。
      expect(db.photoMeta.count(includeDeleted: true), 10);
    });
  });
}
