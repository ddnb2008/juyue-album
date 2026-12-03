import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

import '../helpers/db_kit.dart';

/// photo_meta DAO 与 schema v1 的黄金行为测试（宿主 sqlite3 直连，无 mock）。
void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  PhotoMeta meta(
    String id, {
    String? sha,
    String dir = 'Camera',
    int w = 3072,
  }) =>
      PhotoMeta(
        id: id,
        path: '/storage/emulated/0/DCIM/$dir/img_$id.jpg',
        dirName: dir,
        sha256: sha ?? 'sha_$id',
        modality: MediaModality.photo,
        width: w,
        height: w * 4 ~/ 3,
        exifTime: DateTime.fromMillisecondsSinceEpoch(1770000000000),
        timeSource: TimeSource.exif,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1770000000000),
      );

  test('upsert + findById 全字段往返（含 phash 64bit / gps / dirName）', () {
    final m = meta('a1', sha: 'abc').copyWith(
      phash: 0x7FFFFFFFFFFFFFFF,
      gpsLat: 36.0671,
      gpsLng: 120.3826,
      orientation: 1,
      thumbPath: '/data/user/0/app/files/thumbs/a1.jpg',
    );
    db.photoMeta.upsert(m);

    final got = db.photoMeta.findById('a1')!;
    expect(got.dirName, 'Camera');
    expect(got.sha256, 'abc');
    expect(got.phash, 0x7FFFFFFFFFFFFFFF);
    expect(got.gpsLat, closeTo(36.0671, 1e-9));
    expect(got.gpsLng, closeTo(120.3826, 1e-9));
    expect(got.exifSrc, 'exif');
    expect(got.modality, MediaModality.photo);
    expect(got.width, 3072);
    expect(got.deleted, isFalse);
  });

  test('upsert 同 id 覆盖：新值生效', () {
    db.photoMeta.upsert(meta('a1', sha: 's1'));
    db.photoMeta.upsert(meta('a1', sha: 's2').copyWith(width: 999));
    final got = db.photoMeta.findById('a1')!;
    expect(got.sha256, 's2');
    expect(got.width, 999);
    expect(db.photoMeta.count(), 1);
  });

  test('sha256 查重：同内容不同资产各占一行，findIdBySha256 命中', () {
    // 对应真实测试集 Alipay 重复对（p00003/p00004 同 sha256）。
    db.photoMeta.upsert(meta('p3', sha: 'dup', dir: 'Alipay'));
    db.photoMeta.upsert(meta('p4', sha: 'dup', dir: 'Alipay'));
    expect(db.photoMeta.count(), 2);
    expect(db.photoMeta.findIdBySha256('dup'), isNotNull);
    expect(db.photoMeta.findIdBySha256('absent'), isNull);
  });

  test('markAbsent 软删缺席行，count 区分软删', () {
    db.photoMeta.upsert(meta('p1'));
    db.photoMeta.upsert(meta('p2'));
    final n = db.photoMeta.markAbsent({'p1'});
    expect(n, 1);
    expect(db.photoMeta.count(), 1);
    expect(db.photoMeta.count(includeDeleted: true), 2);
  });

  test('重复 open 迁移幂等（user_version 已达标不再报错）', () {
    final again = AppDatabase.openAt(db.file);
    expect(again.photoMeta.count(includeDeleted: true), 0);
    again.close();
  });

  test('allIds 含软删行（增量 diff 不得把已删图当新增）', () {
    db.photoMeta.upsert(meta('p1'));
    db.photoMeta.upsert(meta('p2'));
    db.photoMeta.markDeleted(['p2']);
    expect(db.photoMeta.listAll().map((m) => m.id), ['p1']);
    expect(db.photoMeta.allIds(), {'p1', 'p2'});
  });
}
