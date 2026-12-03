/// S3② 活成员命名输入锁（review-fix-1 L1）：软删照片即使在 tags/ocr
/// 全量表中留有行，也不得作为 NamingService 构造输入泄漏到 listing。
/// 用真实 AppDatabase + liveClusterMembers() 复刻 _runNamingService 的输入过滤。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/naming_service.dart';

void main() {
  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('naming_live_members_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    for (final id in ['live', 'dead']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: id,
        sha256: 's-$id',
        modality: MediaModality.photo,
        thumbPath: thumb.path,
      ));
    }
    db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'dead'");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 2, ?, 0, 0)",
        [Float32List(4).buffer.asUint8List()]);
    for (final id in ['live', 'dead']) {
      db.db.execute(
          "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('$id', 'c1', 0.1)");
    }
    // 全量表仍含软删照片的 OCR 与标签——这正是泄漏面。
    db.ocrMeta.upsert(OcrRow(
        photoId: 'live',
        text: '活图说明',
        density: 0.06,
        nBlocks: 2,
        status: 'done',
        source: 'test'));
    db.ocrMeta.upsert(OcrRow(
        photoId: 'dead',
        text: '软删私有文本',
        density: 0.06,
        nBlocks: 2,
        status: 'done',
        source: 'test'));
    db.photoTag.upsert(PhotoTagRow(
        photoId: 'dead',
        mainTag: 1,
        subTags: const [],
        scores: const [],
        rawTags: const [],
        quality: 0));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('liveClusterMembers 只返活成员，软删照片不写回命名输入', () {
    final members = db.clusterDao.liveClusterMembers();
    expect(members.length, 1, reason: '软删成员必须从簇成员查询消失');
    expect(members.single.photoId, 'live');
    expect(members.single.clusterId, 'c1');
  });

  test('软删 OCR 原文不进 buildListing，活成员文本照常可见', () {
    final liveIds = {for (final m in db.photoMeta.listAll()) m.id};
    final tags = {
      for (final t in db.photoTag.listAll())
        if (liveIds.contains(t.photoId)) t.photoId: t,
    };
    final ocr = {
      for (final o in db.ocrMeta.listAll())
        if (liveIds.contains(o.photoId)) o.photoId: o,
    };
    final clusters = <String, List<String>>{};
    for (final r in db.clusterDao.liveClusterMembers()) {
      clusters.putIfAbsent(r.clusterId, () => []).add(r.photoId);
    }
    expect(db.ocrMeta.listAll().map((o) => o.photoId), contains('dead'),
        reason: '前置条件：底层 OCR 表仍有软删行');
    expect(ocr.containsKey('dead'), isFalse,
        reason: '修复前直接全表传入 NamingService，软删 OCR 会被拼进 listing');

    final svc = NamingService(tags: tags, ocr: ocr, clusters: clusters);
    final listing = svc.buildListing(
        svc.routeClusters().map((r) => r).toList(), NamingRoute.ocr);
    expect(listing, contains('活图说明'));
    expect(listing.contains('软删私有文本'), isFalse,
        reason: '软删 OCR 文本绝不进云端命名 prompt');
  });
}
