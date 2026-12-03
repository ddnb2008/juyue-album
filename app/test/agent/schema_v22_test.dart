import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

import '../helpers/db_kit.dart';

/// schema v22 + 软删持久（spec §3.4）：宿主 sqlite3 直连，全合成数据。
void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  PhotoMeta meta(String id, {bool deleted = false}) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 10),
        deleted: deleted,
      );

  test('user_version = 36', () {
    final v = db.db.select('PRAGMA user_version').first.values.first as int;
    expect(v, 36);
  });

  group('user_album / album_photo / user_tag', () {
    test('建册-加图-查回闭环', () {
      final id = db.userAlbum.createAlbum('青岛');
      db.userAlbum.addToAlbum(id, ['p1', 'p2']);
      expect(db.userAlbum.albumPhotoIds(id), ['p1', 'p2']);
      expect(db.userAlbum.albumIdByName('青岛'), id);
      expect(db.userAlbum.listAlbums().map((e) => e.$2), contains('青岛'));
    });

    test('同名相册抛唯一约束异常', () {
      db.userAlbum.createAlbum('青岛');
      expect(() => db.userAlbum.createAlbum('青岛'),
          throwsA(isA<SqliteException>()));
    });

    test('加图幂等（INSERT OR IGNORE）', () {
      final id = db.userAlbum.createAlbum('a');
      db.userAlbum.addToAlbum(id, ['p1']);
      db.userAlbum.addToAlbum(id, ['p1']);
      expect(db.userAlbum.albumPhotoIds(id), ['p1']);
    });

    test('标签增删与按 tag 召回', () {
      db.userAlbum.addTags(['p1', 'p2'], ['青岛', '海边']);
      db.userAlbum.addTags(['p3'], ['青岛']);
      expect(db.userAlbum.tagsOf('p1'), ['青岛', '海边']);
      expect(db.userAlbum.photoIdsWithTag('青岛'), ['p1', 'p2', 'p3']);
      db.userAlbum.removeTags(['p1'], ['青岛']);
      expect(db.userAlbum.photoIdsWithTag('青岛'), ['p2', 'p3']);
    });
  });

  group('软删持久（spec §3.4：重扫不复活）', () {
    test('软删后重扫同 id 不复活', () {
      db.photoMeta.upsert(meta('p1'));
      db.photoMeta.markDeleted(['p1']);
      db.photoMeta.upsert(meta('p1')); // 重扫：deleted=false 同 id 再 upsert
      expect(db.photoMeta.count(includeDeleted: true), 1);
      expect(db.photoMeta.listAll(), isEmpty); // 仍是软删
    });

    test('未软删的照常更新（MAX 不误伤）', () {
      db.photoMeta.upsert(meta('p1'));
      db.photoMeta.upsert(meta('p1')); // 正常重扫
      expect(db.photoMeta.listAll(), hasLength(1));
    });

    test('restore 是恢复唯一入口', () {
      db.photoMeta.upsert(meta('p1'));
      db.photoMeta.markDeleted(['p1']);
      db.photoMeta.restore(['p1']);
      expect(db.photoMeta.listAll(), hasLength(1));
    });
  });
}
