import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';

void main() {
  test('本地档 dedup 成员拷贝：member 获得 rep 的 ocr_meta/visual_vec', () {
    // 创建临时数据库
    final dbFile = File('${Directory.systemTemp.createTempSync('local_dedup_copy').path}/album.db');
    final db = AppDatabase.openAt(dbFile);

    // 构造 rep 和 member 两行 photo_meta
    final rep = PhotoMeta(
      id: 'rep001',
      path: '/fake/rep.jpg',
      sha256: 'rep_sha',
      modality: MediaModality.photo,
      kind: 'image',
      thumbPath: '/fake/rep_thumb.jpg',
      width: 100,
      height: 100,
    );
    final member = PhotoMeta(
      id: 'member001',
      path: '/fake/member.jpg',
      sha256: 'member_sha',
      modality: MediaModality.photo,
      kind: 'image',
      thumbPath: '/fake/member_thumb.jpg',
      width: 100,
      height: 100,
    );
    db.photoMeta.upsert(rep);
    db.photoMeta.upsert(member);

    // dedup_merge: member → rep
    db.dedupMerge.replaceAll([
      MergeGroup(memberId: member.id, keepId: rep.id, stage: 's2'),
    ]);

    // rep 有 ocr_meta 和 visual_vec
    db.ocrMeta.upsert(OcrRow(
      photoId: rep.id,
      text: '测试文本',
      density: 0.1,
      nBlocks: 5,
      status: 'done',
      source: 'local_ocr',
    ));
    db.visualVec.upsert(rep.id, Float32List.fromList([0.1, 0.2, 0.3]));

    // 模拟 enrich 收尾路径：skipMap 从 dedup_merge 表构造
    final skipMap = db.dedupMerge.loadSkipMap();
    applyDedupMemberCopies(db, [member], skipMap);

    // 断言：member 拿到了 ocr_meta 行（source='enrich_fc_copy'）
    final memberOcr = db.ocrMeta.get(member.id);
    expect(memberOcr, isNotNull, reason: 'member should have OCR row after copy');
    expect(memberOcr!.text, '测试文本');
    expect(memberOcr.source, 'enrich_fc_copy');

    // 断言：member 拿到了 visual_vec 拷贝
    final memberVis = db.visualVec.get(member.id);
    expect(memberVis, isNotNull, reason: 'member should have visual_vec after copy');
    expect(memberVis!.length, 3);
    expect(memberVis[0], closeTo(0.1, 0.001));
    expect(memberVis[1], closeTo(0.2, 0.001));
    expect(memberVis[2], closeTo(0.3, 0.001));

    // 清理
    db.db.close();
    dbFile.parent.deleteSync(recursive: true);
  });
}