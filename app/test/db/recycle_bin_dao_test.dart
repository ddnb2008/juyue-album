library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

import '../helpers/db_kit.dart';

void main() {
  late AppDatabase db;

  // 真变体保留（T16 报告列名）：fileName/mediaSource/textDominant/专属日期惯例
  PhotoMeta meta(String id, {DateTime? t}) => PhotoMeta(
      id: id, path: '/$id.jpg', sha256: 's-$id', dirName: 'Camera',
      fileName: '$id.jpg', modality: MediaModality.photo,
      mediaSource: MediaSource.camera, textDominant: false,
      timeSource: TimeSource.exif, exifTime: t ?? DateTime(2026, 7, 15));

  setUp(() {
    db = tempDb();
  });

  test('markDeleted 盖 deleted_at 时间戳；restore 清除且只回 deleted=1', () {
    db.photoMeta.upsert(meta('p1'));
    db.photoMeta.upsert(meta('p2'));
    db.photoMeta.markDeleted(['p1']);
    final listed = db.photoMeta.listDeleted();
    expect(listed, hasLength(1));
    expect(listed.first.id, 'p1');
    expect(listed.first.deletedAt.difference(DateTime.now()).abs(),
        lessThan(const Duration(minutes: 1)));

    expect(db.photoMeta.restore(['p1']), 1);
    expect(db.photoMeta.listDeleted(), isEmpty);
    expect(db.photoMeta.listAll().map((m) => m.id), contains('p1'));

    // deleted=2 永不恢复；且点查不「装活」（_fromRow 判定改 != 0）
    db.photoMeta.markDeleted(['p2']);
    db.photoMeta.hideForever(['p2']);
    expect(db.photoMeta.restore(['p2']), 0);
    expect(db.photoMeta.listAll().map((m) => m.id), isNot(contains('p2')));
    expect(db.photoMeta.findById('p2')!.deleted, isTrue);
  });

  test('purgeExpired：窗口外的 deleted=1 转 2，窗口内保留', () {
    db.photoMeta.upsert(meta('old'));
    db.photoMeta.upsert(meta('fresh'));
    db.photoMeta.markDeleted(['old', 'fresh']);
    // 直接改时间戳模拟 31 天前删除（DAO 不提供回填入口，测试走 SQL）
    db.db.execute(
        "UPDATE photo_meta SET deleted_at = ? WHERE id = 'old'",
        [DateTime.now()
            .subtract(const Duration(days: 31))
            .millisecondsSinceEpoch]);
    final n = db.photoMeta.purgeExpired();
    expect(n, 1);
    expect(db.photoMeta.listDeleted().map((d) => d.id), ['fresh']);
    expect(db.photoMeta.restore(['old']), 0); // 已转墓碑
  });

  test('listDeleted 按 deleted_at 倒序；hideForever 后消失', () {
    db.photoMeta.upsert(meta('a'));
    db.photoMeta.upsert(meta('b'));
    db.photoMeta.markDeleted(['a']);
    db.photoMeta.markDeleted(['b']);
    // SQL 回填错开时间戳：两次 markDeleted 可能落在同一毫秒，平局顺序不定
    final base = DateTime.now().millisecondsSinceEpoch;
    db.db.execute("UPDATE photo_meta SET deleted_at = ? WHERE id = 'a'",
        [base - 60000]);
    db.db.execute("UPDATE photo_meta SET deleted_at = ? WHERE id = 'b'",
        [base]);
    expect(db.photoMeta.listDeleted().map((d) => d.id).toList(), ['b', 'a']);
    expect(db.photoMeta.hideForever(['b']), 1);
    expect(db.photoMeta.listDeleted().map((d) => d.id), ['a']);
  });
}
