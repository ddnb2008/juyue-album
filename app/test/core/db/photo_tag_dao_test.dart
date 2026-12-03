library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';

import '../../helpers/db_kit.dart';

void main() {
  late AppDatabase db;
  setUp(() {
    db = tempDb();
  });

  test('upsertMainTag 既存行只改 main_tag，其他列保持不变', () {
    // 先写入含富标签的完整行
    final original = PhotoTagRow(
      photoId: 'photo_001',
      mainTag: 3,
      subTags: ['风景', '山脉'],
      scores: [0.95, 0.87],
      rawTags: [
        ['landscape', 0.98],
        ['mountain', 0.92]
      ],
      quality: 0.88,
    );
    db.photoTag.upsert(original);

    // 验证初始状态
    final before = db.photoTag.get('photo_001');
    expect(before, isNotNull);
    expect(before!.mainTag, 3);
    expect(before.subTags, ['风景', '山脉']);
    expect(before.scores, [0.95, 0.87]);
    expect(before.rawTags, [
      ['landscape', 0.98],
      ['mountain', 0.92]
    ]);
    expect(before.quality, 0.88);

    // 列定向更新：只改 main_tag
    db.photoTag.upsertMainTag('photo_001', 5);

    // 验证：main_tag 变了，其他列字节级不变
    final after = db.photoTag.get('photo_001');
    expect(after, isNotNull);
    expect(after!.mainTag, 5); // 唯一变化
    expect(after.subTags, ['风景', '山脉']); // 保持不变
    expect(after.scores, [0.95, 0.87]); // 保持不变
    expect(after.rawTags, [
      ['landscape', 0.98],
      ['mountain', 0.92]
    ]); // 保持不变
    expect(after.quality, 0.88); // 保持不变
  });

  test('upsertMainTag 新 id 插入带默认值', () {
    // 新 photo_id，库中不存在
    db.photoTag.upsertMainTag('new_photo_999', 2);

    final row = db.photoTag.get('new_photo_999');
    expect(row, isNotNull);
    expect(row!.photoId, 'new_photo_999');
    expect(row.mainTag, 2);
    // 其他字段应为默认值
    expect(row.subTags, isEmpty);
    expect(row.scores, isEmpty);
    expect(row.rawTags, isEmpty);
    expect(row.quality, 0.0);
  });
}
