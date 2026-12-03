/// schema v36 迁移测试（2026-11-26 E3/S14：退役四张死表）。
///
/// text_vec（v2）/ rerank_cache（v3）/ text_block_vec + idx_tbv_photo（v5）/
/// cluster_label_vec（v12）自建立起无写入口；升 v36 整体 DROP，photo 行不动。
///
/// 为何四张全删、不为老包保留任何一张：v35 及更早的包每次检索都会执行
/// `db.clusterLabelVec.loadAll()`（search_service.dart:505），所以 v35 及
/// 更早的包打开 v36 库会在检索时报 `no such table`——只有 debug 降级安装
/// 能走到这里，因为 Android 禁止 release 降级。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/search/search_service.dart';

const _deadObjects = [
  'text_vec', 'rerank_cache', 'text_block_vec', 'idx_tbv_photo', 'cluster_label_vec',
];

/// 升 v36 前的原样 DDL（行内容无所谓，只验 DROP 不碰活表）。
const _deadDdl = [
  'CREATE TABLE text_vec (photo_id TEXT PRIMARY KEY, vec BLOB NOT NULL,'
      ' dim INTEGER NOT NULL, model TEXT NOT NULL, created_at INTEGER NOT NULL)',
  'CREATE TABLE rerank_cache (query_hash TEXT NOT NULL, photo_id TEXT NOT NULL,'
      ' score REAL NOT NULL, created_at INTEGER NOT NULL,'
      ' PRIMARY KEY (query_hash, photo_id))',
  'CREATE TABLE text_block_vec (block_id TEXT PRIMARY KEY, photo_id TEXT NOT NULL,'
      ' vec BLOB NOT NULL, dim INTEGER NOT NULL, created_at INTEGER NOT NULL)',
  'CREATE INDEX idx_tbv_photo ON text_block_vec(photo_id)',
  'CREATE TABLE cluster_label_vec (cluster_id TEXT PRIMARY KEY, name TEXT NOT NULL,'
      ' name_hash TEXT NOT NULL, vec BLOB NOT NULL, dim INTEGER NOT NULL,'
      ' created_at INTEGER NOT NULL)',
];

/// 在新库上复刻 v35 终态：建回四张死表、各写一行、photo 三行、版本回拨 35。
void seedV35(File dbFile) {
  final old = AppDatabase.openAt(dbFile);
  for (final sql in _deadDdl) {
    old.db.execute(sql);
  }
  old.db.execute("INSERT INTO text_vec VALUES ('p1', x'00000000', 1, 'm', 0)");
  old.db.execute("INSERT INTO rerank_cache VALUES ('h', 'p1', 0.5, 0)");
  old.db.execute("INSERT INTO text_block_vec VALUES ('b1', 'p1', x'00000000', 1, 0)");
  old.db.execute(
      "INSERT INTO cluster_label_vec VALUES ('c1', 'n', 'nh', x'00000000', 1, 0)");
  for (var i = 0; i < 3; i++) {
    old.photoMeta.upsert(PhotoMeta(
        id: 'p$i', path: '/p$i.jpg', sha256: 's$i', modality: MediaModality.photo));
  }
  old.db.execute('PRAGMA user_version = 35');
  old.close();
}

List<String> deadObjectsIn(AppDatabase db) => db.db
    .select(
        'SELECT name FROM sqlite_master WHERE name IN '
        '(${List.filled(_deadObjects.length, '?').join(', ')})',
        _deadObjects)
    .map((r) => r['name'] as String)
    .toList();

class _FixedEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async =>
      Float32List.fromList([1, 0, 0, 0]);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late File dbFile;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('mig36');
    dbFile = File('${tmp.path}/album.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('v35 老库 → 升 v36：四张死表与索引消失、photo 行零改动、完整性 ok', () {
    seedV35(dbFile);
    final upgraded = AppDatabase.openAt(dbFile);
    addTearDown(upgraded.close);

    expect(upgraded.db.select('PRAGMA user_version').first['user_version'], 36);
    expect(AppDatabase.schemaVersion, 36);
    expect(deadObjectsIn(upgraded), isEmpty, reason: '四张死表与 idx_tbv_photo 须全部 DROP');
    expect(upgraded.db.select('PRAGMA integrity_check').first.values.first, 'ok');
    final rows = upgraded.photoMeta.listAll().map((m) => (m.id, m.sha256)).toSet();
    expect(rows, {('p0', 's0'), ('p1', 's1'), ('p2', 's2')}, reason: '活表行不动');
  });

  test('升 v36 后的库跑一次 v3 检索照常返回（死表读取点已随分支删除）', () async {
    seedV35(dbFile);
    final db = AppDatabase.openAt(dbFile);
    addTearDown(db.close);
    final svc = SearchService(db: db, embedder: _FixedEmbedder());
    final r = await svc.search('测试', mode: 'v3');
    expect(r.items, isEmpty, reason: '库里没有向量，检索如实空结果');
  });
}
