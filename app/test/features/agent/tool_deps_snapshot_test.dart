/// P7：轮内 photo_meta 快照——一轮里多次工具调用只加载一次全表；写钩与
/// 标量校验（照片数 / 最大 id / 向量行数）兜失效；结果仍是最新在前。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_query.dart';

import '../../agent/tool_query_test_helpers.dart' as h;
import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = tempDb());

  PhotoMeta dated(String id, DateTime? t) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: t == null ? TimeSource.none : TimeSource.exif,
        exifTime: t,
      );

  test('同一轮两次 query_photos 只加载一次 photo_meta，结果与逐次全量加载相同',
      () async {
    for (var i = 1; i <= 5; i++) {
      db.photoMeta.upsert(dated('p$i', DateTime(2026, 11, i)));
    }
    final deps = h.toolDeps(db);
    final a = await queryPhotos({}, deps);
    final b = await queryPhotos({}, deps);
    expect(deps.debugPhotoMetaLoads, 1, reason: '同一轮第二次调用复用快照');
    final fresh = await queryPhotos({}, h.toolDeps(db));
    expect(b.candidateIds, fresh.candidateIds);
    expect(b.text, fresh.text);
    expect(a.candidateIds, ['p5', 'p4', 'p3', 'p2', 'p1']);
  });

  test('工具写库（onLibraryWrite）后快照失效', () async {
    db.photoMeta.upsert(dated('p1', DateTime(2026, 11, 1)));
    var bumps = 0;
    final deps =
        ToolDeps(db: db, search: h.noSearch(), onLibraryWrite: () => bumps++);
    expect((await queryPhotos({}, deps)).candidateIds, ['p1']);
    expect(deps.debugPhotoMetaLoads, 1);
    // 写钩先让快照失效再转发；快照只认写钩（照片数 / 最大 id 另有标量校验）。
    db.photoMeta.upsert(dated('p2', DateTime(2026, 11, 2)));
    deps.onLibraryWrite?.call();
    expect(bumps, 1);
    final after = await queryPhotos({}, deps);
    expect(after.candidateIds, ['p2', 'p1']);
    expect(deps.debugPhotoMetaLoads, 2);
  });

  test('照片数或最大 id 变化后快照失效（未经写钩）', () async {
    db.photoMeta.upsert(dated('p1', DateTime(2026, 11, 1)));
    final deps = h.toolDeps(db);
    expect((await queryPhotos({}, deps)).candidateIds, ['p1']);
    expect(deps.debugPhotoMetaLoads, 1);
    // 照片数变（新增）→ 重载
    db.photoMeta.upsert(dated('p2', DateTime(2026, 11, 2)));
    expect((await queryPhotos({}, deps)).candidateIds, ['p2', 'p1']);
    expect(deps.debugPhotoMetaLoads, 2, reason: '活照片数变化触发重载');
    // 照片数不变、最大活 id 变（删 p2 同时加 p3）→ 重载
    db.photoMeta.markDeleted(['p2']);
    db.photoMeta.upsert(dated('p3', DateTime(2026, 11, 3)));
    expect((await queryPhotos({}, deps)).candidateIds, ['p3', 'p1']);
    expect(deps.debugPhotoMetaLoads, 3, reason: '最大活 id 变化触发重载');
    // 向量行数变 → 重载
    db.visualVec.upsert('p1', Float32List(8));
    expect((await queryPhotos({}, deps)).candidateIds, ['p3', 'p1']);
    expect(deps.debugPhotoMetaLoads, 4, reason: '向量行数变化触发重载');
  });

  test('query_photos 结果仍是最新在前（升序快照输入）', () async {
    for (var i = 1; i <= 13; i++) {
      db.photoMeta.upsert(dated('p$i', DateTime(2026, 11, i)));
    }
    final out = await queryPhotos({}, h.toolDeps(db));
    expect(out.candidateIds!.take(3), ['p13', 'p12', 'p11']);
    expect(out.showPhotoIds.take(3), ['p13', 'p12', 'p11']);
    // 无拍摄时间的行垫底（与 listAll 的 nulls-last 同款）
    db.photoMeta.upsert(dated('undated', null));
    final out2 = await queryPhotos({}, h.toolDeps(db));
    expect(out2.candidateIds!.last, 'undated');
    expect(out2.candidateIds!.first, 'p13');
  });
}
