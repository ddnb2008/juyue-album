/// 事件索引批量嵌入测试（2026-09-19）：embedTextBatch 分块 + 索引行落库。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/features/events/event_index_service.dart';

/// 记录调用批次的假嵌入器（返回全 0.5 向量）。
class _FakeEmbedder implements EmbeddingClient {
  final batches = <int>[];
  @override
  Future<Float32List> embedOne(File thumb) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<Float32List> embedText(String text) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async {
    batches.add(texts.length);
    return [for (final _ in texts) Float32List(AppConfig.embeddingDim)];
  }

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async =>
      const [];
}

/// 嵌入必然失败的假嵌入器（原子性测试，2026-09-29 审计批）。
class _FailingEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedOne(File thumb) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<Float32List> embedText(String text) async =>
      Float32List(AppConfig.embeddingDim);
  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      throw Exception('maas down');
  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async =>
      const [];
}

void main() {
  test('rebuild 走批量（16/块）且行数一致', () async {
    final dbFile = File(
        '${Directory.systemTemp.createTempSync('evtidx').path}/album.db');
    final db = AppDatabase.openAt(dbFile);
    addTearDown(() => dbFile.parent.deleteSync(recursive: true));
    // 种子：1 个事件 20 张照片 → 索引 1 条事件行；再补 20 个命名簇
    // 造 21 条索引行（跨 2 批）。
    for (var i = 0; i < 20; i++) {
      db.db.execute(
          "INSERT INTO photo_meta(id, path, sha256, modality, deleted, created_at) "
          "VALUES ('p$i', 'p', 's', 'photo', 0, 0)");
      db.db.execute(
          "INSERT INTO photo_event(photo_id, event_key) VALUES ('p$i', 'e1')");
    }
    db.db.execute(
        "INSERT INTO event(event_key, cluster_id, name, category, n, start_t, end_t, span_h, name_src) "
        "VALUES ('e1', 'cx', '生日聚会', '其他', 20, 1000, 2000, 1, 'vlm')");
    for (var i = 0; i < 20; i++) {
      db.db.execute(
          "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) "
          "VALUES ('c$i', '簇$i', 1, x'00000000', 1, 0)");
      db.db.execute(
          "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p$i', 'c$i', 0.1)");
    }

    final emb = _FakeEmbedder();
    final n = await EventIndexService(db, emb).rebuild();
    expect(n, 21); // 1 事件 + 20 簇（簇无多张事件时兜底）
    expect(emb.batches, [16, 5]); // 21 条 → 两批
    expect(
        db.db.select('SELECT COUNT(*) c FROM event_index').first['c'], 21);
    db.close();
  });

  test('重建中途嵌入失败：旧索引原样保留（原子性）', () async {
    final dbFile = File(
        '${Directory.systemTemp.createTempSync('evtidx').path}/album.db');
    final db = AppDatabase.openAt(dbFile);
    addTearDown(() => dbFile.parent.deleteSync(recursive: true));
    // 旧索引：直接植入 1 条（模拟上一轮成功重建的存量）。
    db.db.execute(
        "INSERT INTO event_index(key, type, name, text, n_photos, start_t, end_t, vec, idx_hash) "
        "VALUES ('k_old', 'event', '旧名', '旧文本', 1, 0, 0, x'00000000', 'old')");
    // 种子：1 事件 2 张照片（n>=2 才进 L2）→ 1 条新行待嵌。
    for (var i = 0; i < 2; i++) {
      db.db.execute(
          "INSERT INTO photo_meta(id, path, sha256, modality, deleted, created_at) "
          "VALUES ('p$i', 'p', 's', 'photo', 0, 0)");
      db.db.execute(
          "INSERT INTO photo_event(photo_id, event_key) VALUES ('p$i', 'e1')");
    }
    db.db.execute(
        "INSERT INTO event(event_key, cluster_id, name, category, n, start_t, end_t, span_h, name_src) "
        "VALUES ('e1', 'cx', '生日聚会', '其他', 2, 1000, 2000, 1, 'vlm')");

    await expectLater(
        EventIndexService(db, _FailingEmbedder()).rebuild(),
        throwsException);
    expect(db.db.select('SELECT COUNT(*) c FROM event_index').first['c'], 1,
        reason: '旧索引保留，不落半截');
    expect(db.db.select('SELECT idx_hash FROM event_index').first['idx_hash'],
        'old');
    db.close();
  });
}
