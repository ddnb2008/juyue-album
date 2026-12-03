/// fix-round1 MINOR 回归锁（2026-11-10）：purgeExpired 是尽力而为的懒清理，
/// 但它原来在 openAt 的 open/migrate try 之外——clock_guard 懒建/守卫写入
/// 一旦抛（SQLITE_BUSY/坏页），整个库被判定「打不开」。修后：清理失败只
/// debugPrint + 跳过本轮，openAt 照常返回可用库。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  test('purgeExpired 抛错 → openAt 不炸、仍返回可用库', () {
    final tmp = Directory.systemTemp.createTempSync('purge_degrade_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final f = File('${tmp.path}${Platform.pathSeparator}album.db');

    // 第一次打开：建 schema；purgeExpired 懒建 clock_guard。
    final first = AppDatabase.openAt(f);
    first.close();

    // 换弹（确定性破坏，零 DAO 签名改动）：把 clock_guard 表换成同名 VIEW
    // ——CREATE TABLE IF NOT EXISTS 对已存在同名对象是静默 no-op，SELECT
    // 仍通（守卫读出 1 行），随后的守卫写入 INSERT INTO 必然抛
    // 「cannot modify clock_guard because it is a view」。不依赖时钟/行数据。
    final raw = sqlite3.open(f.path);
    raw.execute('DROP TABLE IF EXISTS clock_guard');
    raw.execute('CREATE VIEW clock_guard AS SELECT 1 AS id, 2 AS last_seen_ms');
    raw.close();

    // 关键断言一：openAt 不抛（修前 SqliteException 直接逃出函数体）。
    late AppDatabase db;
    try {
      db = AppDatabase.openAt(f);
    } catch (e) {
      fail('purgeExpired 失败把开库整个带崩（应降级跳过本轮清理）: $e');
    }
    addTearDown(db.close);

    // 关键断言二：返回的库真实可用——能建行、能查。
    db.photoMeta.upsert(PhotoMeta(
      id: 'probe_p1',
      path: '/probe/p1.jpg',
      sha256: 'probe_sha_p1',
      modality: MediaModality.photo,
      thumbPath: '/probe/thumb_p1.jpg',
    ));
    expect(db.photoMeta.listAll().map((m) => m.id), contains('probe_p1'));
  });
}
