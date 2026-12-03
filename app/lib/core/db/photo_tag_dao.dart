/// 图片标签 DAO（簇链移植一期，schema v13）。
///
/// 双路标签并存：
/// - main_tag (0-7)：8 类锚文本（P0 tag_fusion_v2 映射表移植），用于事件命名/分类；
/// - raw_tags：danbooru FC 原始标签 [[tag, score], ...]，用于四级命名 L3 实物簇判据；
/// - quality：meta_photo 质量分（max(realistic, photorealistic)），低于阈值可降权。
///
/// 断点续跑口径：donePhotoIds() 返回已打标 photo_id（tagger_controller 跳过）。
/// dedup skip：tagger 阶段跳过 dedup_merge skipMap 成员（结果拷代表，同 P0 口径）。
library;

import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

class PhotoTagRow {
  const PhotoTagRow({
    required this.photoId,
    required this.mainTag,
    required this.subTags,
    required this.scores,
    required this.rawTags,
    required this.quality,
  });

  final String photoId;
  final int mainTag; // 0-7 八类锚文本
  final List<String> subTags; // 次级标签（top 3-5）
  final List<double> scores; // 对应 subTags 的分数
  final List<List<dynamic>> rawTags; // danbooru 原始 [[tag, score], ...]
  final double quality; // meta_photo 质量分

  /// 头内容词（剔除元标签后的 top tag）
  String? get headContentTag {
    if (rawTags.isEmpty) return null;
    for (final t in rawTags) {
      if (t.length >= 2 && t[0] is String && t[1] is num) {
        final tag = t[0] as String;
        if (!_metaTags.contains(tag)) return tag;
      }
    }
    return null;
  }
}

/// 元标签集合（P0 META_TAGS 移植）：不参与命名判据的元描述词
const _metaTags = {
  'realistic', 'photorealistic', 'highres', 'absurdres', 'huge_filesize',
  'commentary', 'commentary_request', 'translation_request', 'translated',
  'tagme', 'please_translate', 'copyright_request', 'artist_request',
  'character_request', 'what', 'where', 'who', 'when', 'source_request',
  'bad_id', 'bad_pixiv_id', 'bad_twitter_id', 'bad_tumblr_id',
  'bad_deviantart_id', 'bad_nicoseiga_id', 'bad_yandere_id',
  'image_sample', 'cropped', 'trimmed', 'out_of_frame', 'partially_commented',
  'partially_annotated', 'partially_watermarked', 'duplicate',
};

class PhotoTagDao {
  PhotoTagDao(this.db);

  final Database db;

  void upsert(PhotoTagRow r) {
    db.execute(
      'INSERT OR REPLACE INTO photo_tag(photo_id, main_tag, sub_tags, scores, raw_tags, quality, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        r.photoId,
        r.mainTag,
        jsonEncode(r.subTags),
        jsonEncode(r.scores),
        jsonEncode(r.rawTags),
        r.quality,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// 列定向安全原语：只更新 main_tag，其他列（sub_tags/scores/raw_tags/quality）
  /// 保持不变。
  ///
  /// 2026-11-11 陷阱：全量返回+INSERT OR REPLACE 会静默抹 enrich 富标签；
  /// 本方法为列定向安全原语，ON CONFLICT 只 SET main_tag=excluded.main_tag。
  void upsertMainTag(String photoId, int mainTag) {
    db.execute(
      'INSERT INTO photo_tag(photo_id, main_tag, created_at) '
      'VALUES (?, ?, ?) '
      'ON CONFLICT(photo_id) DO UPDATE SET main_tag=excluded.main_tag',
      [photoId, mainTag, DateTime.now().millisecondsSinceEpoch],
    );
  }

  PhotoTagRow? get(String photoId) {
    final rows = db.select(
      'SELECT photo_id, main_tag, sub_tags, scores, raw_tags, quality FROM photo_tag WHERE photo_id = ?',
      [photoId],
    );
    if (rows.isEmpty) return null;
    return _fromRow(rows.first);
  }

  /// 已完成集合（断点续跑跳过口径）。
  Set<String> donePhotoIds() => {
        for (final r in db.select('SELECT photo_id FROM photo_tag'))
          r['photo_id'] as String,
      };

  /// 全库标签列表（命名服务消费）。
  List<PhotoTagRow> listAll() => db
      .select(
        'SELECT photo_id, main_tag, sub_tags, scores, raw_tags, quality FROM photo_tag',
      )
      .map(_fromRow)
      .toList();

  int count() => db.select('SELECT COUNT(*) c FROM photo_tag').first['c'] as int;

  PhotoTagRow _fromRow(Row row) => PhotoTagRow(
        photoId: row['photo_id'] as String,
        mainTag: (row['main_tag'] as int?) ?? 7, // 默认 7=其他
        subTags: (jsonDecode((row['sub_tags'] as String?) ?? '[]') as List).cast<String>(),
        scores: (jsonDecode((row['scores'] as String?) ?? '[]') as List)
            .map((e) => (e as num).toDouble())
            .toList(),
        rawTags: (jsonDecode((row['raw_tags'] as String?) ?? '[]') as List)
            .cast<List<dynamic>>(),
        quality: (row['quality'] as num?)?.toDouble() ?? 0,
      );
}