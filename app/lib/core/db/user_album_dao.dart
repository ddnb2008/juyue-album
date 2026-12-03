/// 用户资产 DAO（schema v22，M6 agent）——用户相册与手打标。
///
/// photo_tag 是管线派生表（重建冲掉），用户写路径恒在本表族
/// （spec §3.3/§3.4）。事务语义：批量写走显式 BEGIN/COMMIT。
library;

import 'package:sqlite3/sqlite3.dart';

class UserAlbumDao {
  UserAlbumDao(this.db);

  final Database db;

  // ---- 相册 ----

  /// 建相册，返回 album_id。重名抛 sqlite3 唯一约束异常
  /// （工具层捕获转校验错误文本让模型自纠）。
  String createAlbum(String name) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = 'ua_$now';
    db.execute(
        'INSERT INTO user_album (album_id, name, created_at) '
        'VALUES (?, ?, ?)',
        [id, name, now]);
    return id;
  }

  List<(String, String)> listAlbums() => db
      .select('SELECT album_id, name FROM user_album ORDER BY created_at')
      .map((r) => (r['album_id'] as String, r['name'] as String))
      .toList();

  String? albumIdByName(String name) {
    final rows = db
        .select('SELECT album_id FROM user_album WHERE name = ? LIMIT 1',
            [name]);
    return rows.isEmpty ? null : rows.first['album_id'] as String;
  }

  String? albumNameById(String albumId) {
    final rows = db.select(
        'SELECT name FROM user_album WHERE album_id = ? LIMIT 1', [albumId]);
    return rows.isEmpty ? null : rows.first['name'] as String;
  }

  void addToAlbum(String albumId, List<String> photoIds) {
    _inTxn(() {
      var now = DateTime.now().millisecondsSinceEpoch;
      for (final id in photoIds) {
        db.execute(
            'INSERT OR IGNORE INTO album_photo '
            '(album_id, photo_id, added_at) VALUES (?, ?, ?)',
            [albumId, id, now]);
        now++;
      }
    });
  }

  /// 相册照片列表，按拍摄时间降序（无时间的排末尾，插入顺序兜底）
  List<String> albumPhotoIds(String albumId) => db
      .select(
          'SELECT ap.photo_id FROM album_photo ap '
          'LEFT JOIN photo_meta pm ON ap.photo_id=pm.id '
          'WHERE ap.album_id=? '
          'ORDER BY pm.exif_time DESC NULLS LAST, ap.rowid',
          [albumId])
      .map((r) => r['photo_id'] as String)
      .toList();

  /// 删除相册（事务删除 album_photo + user_album，照片本体保留）
  void deleteAlbum(String albumId) {
    _inTxn(() {
      db.execute('DELETE FROM album_photo WHERE album_id = ?', [albumId]);
      db.execute('DELETE FROM user_album WHERE album_id = ?', [albumId]);
    });
  }

  /// 从相册移出成员（B3 U2）：照片本体不动，仅删 album_photo 行。
  /// 逐行 DELETE（addToAlbum 同款事务 idiom）：单条 DELETE IN 999 个 id
  /// 再加 album_id 会越 #370 绑定变量天花板口径，逐行天然免疫（i1 的
  /// 「无需分批分支」本意保留——不做 999 切块）。
  void removePhotos(String albumId, List<String> photoIds) {
    _inTxn(() {
      for (final id in photoIds) {
        db.execute(
            'DELETE FROM album_photo WHERE album_id = ? AND photo_id = ?',
            [albumId, id]);
      }
    });
  }

  // ---- 用户标签 ----

  void addTags(List<String> photoIds, List<String> tags) {
    _inTxn(() {
      var now = DateTime.now().millisecondsSinceEpoch;
      for (final p in photoIds) {
        for (final t in tags) {
          db.execute(
              'INSERT OR IGNORE INTO user_tag (photo_id, tag, created_at) '
              'VALUES (?, ?, ?)',
              [p, t, now]);
          now++;
        }
      }
    });
  }

  void removeTags(List<String> photoIds, List<String> tags) {
    if (photoIds.isEmpty || tags.isEmpty) return;
    final pp = List.filled(photoIds.length, '?').join(', ');
    final tp = List.filled(tags.length, '?').join(', ');
    db.execute('DELETE FROM user_tag WHERE photo_id IN ($pp) AND tag IN ($tp)',
        [...photoIds, ...tags]);
  }

  List<String> tagsOf(String photoId) => db
      .select('SELECT tag FROM user_tag WHERE photo_id = ? '
          'ORDER BY rowid',
          [photoId])
      .map((r) => r['tag'] as String)
      .toList();

  /// tag → photo_ids（query_photos tag= 召回路径，spec §9 验收项）。
  List<String> photoIdsWithTag(String tag) => db
      .select('SELECT photo_id FROM user_tag WHERE tag = ? '
          'ORDER BY rowid',
          [tag])
      .map((r) => r['photo_id'] as String)
      .toList();

  void _inTxn(void Function() body) {
    db.execute('BEGIN');
    try {
      body();
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}
