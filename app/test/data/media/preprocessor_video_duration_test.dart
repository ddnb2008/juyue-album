import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/data/media/video_keyframe_extractor.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:photo_manager/photo_manager.dart';

/// Fake AssetEntity for testing processVideo duration extraction.
///
/// Only implements the minimal subset needed by processVideo:
/// - id, width, height, videoDuration, getMediaUrl(), thumbnailDataWithSize()
class FakeAssetEntity implements AssetEntity {
  @override
  final String id;

  @override
  final int width;

  @override
  final int height;

  @override
  final Duration videoDuration;

  // #167 后 processVideo 会读的内容派生成员：显式补默认值，
  // 避免 noSuchMethod 把整条 processVideo 炸进 catch-all。
  @override
  String? get title => null;

  @override
  String? get relativePath => null;

  @override
  double? get latitude => null;

  @override
  double? get longitude => null;

  @override
  int get orientation => 0;

  @override
  DateTime get modifiedDateTime => DateTime.fromMillisecondsSinceEpoch(0);

  final String? _mediaUrl;
  final Uint8List? _thumbnailBytes;

  FakeAssetEntity({
    required this.id,
    this.width = 1920,
    this.height = 1080,
    this.videoDuration = Duration.zero,
    this._mediaUrl,
    this._thumbnailBytes,
  });

  @override
  Future<String?> getMediaUrl({PMProgressHandler? progressHandler, PMCancelToken? cancelToken}) async => _mediaUrl;

  @override
  Future<Uint8List?> thumbnailDataWithSize(ThumbnailSize size, {ThumbnailFormat format = ThumbnailFormat.jpeg, int quality = 100, PMProgressHandler? progressHandler, PMCancelToken? cancelToken, int frame = 0}) async => _thumbnailBytes;

  // Stub out remaining AssetEntity members with defaults/throws
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Fake VideoKeyframeExtractor for testing.
class FakeVideoKeyframeExtractor implements VideoKeyframeExtractor {
  @override
  final Directory cacheDir;

  final List<String> _keyframePaths;

  FakeVideoKeyframeExtractor(this._keyframePaths)
      : cacheDir = Directory.systemTemp.createTempSync('fake_video_extractor_') {
    addTearDown(() => cacheDir.deleteSync(recursive: true));
  }

  @override
  Future<List<String>> extractKeyframes({
    required String assetId,
    required String uri,
    int maxK = 8,
  }) async =>
      _keyframePaths;
}

void main() {
  group('Preprocessor processVideo duration 提取', () {
    test('视频 duration=5s 返 durationMs=5000', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_duration_');
      try {
        // 构造最小化的 Preprocessor
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        // 创建假的视频缩略图文件（首帧）
        final keyframeFile = File('${thumbsDir.path}/fake_keyframe.jpg');
        await keyframeFile.writeAsBytes([0xFF, 0xD8, 0xFF, 0xDB]); // minimal JPEG header

        final extractor = FakeVideoKeyframeExtractor([keyframeFile.path]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        // 创建 mock AssetEntity，videoDuration = 5 秒
        final asset = FakeAssetEntity(
          id: 'test_video_5s',
          width: 1920,
          height: 1080,
          videoDuration: const Duration(seconds: 5),
          mediaUrl: 'file:///fake/video.mp4',
        );

        // 调用 processVideo 并验证返回的 meta 包含正确的 durationMs
        final meta = await preprocessor.processVideo(asset);

        expect(meta, isNotNull);
        expect(meta!.id, equals('test_video_5s'));
        expect(meta.kind, equals('video'));
        expect(meta.durationMs, equals(5000), reason: '视频时长 5 秒应转换为 5000 毫秒');
        expect(meta.width, equals(1920));
        expect(meta.height, equals(1080));

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('视频 duration=0 → durationMs=null', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_zero_');
      try {
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        final keyframeFile = File('${thumbsDir.path}/fake_keyframe.jpg');
        await keyframeFile.writeAsBytes([0xFF, 0xD8, 0xFF, 0xDB]);

        final extractor = FakeVideoKeyframeExtractor([keyframeFile.path]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        // duration = 0 → 应存储 null
        final asset = FakeAssetEntity(
          id: 'test_video_zero',
          videoDuration: Duration.zero,
          mediaUrl: 'file:///fake/video.mp4',
        );

        final meta = await preprocessor.processVideo(asset);

        expect(meta, isNotNull);
        expect(meta!.durationMs, isNull, reason: 'Duration.zero 应转换为 null');

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('视频 getMediaUrl 返回 null → processVideo 返回 null（不入库）', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_no_url_');
      try {
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        final extractor = FakeVideoKeyframeExtractor([]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        // getMediaUrl 返回 null → 应跳过该视频
        final asset = FakeAssetEntity(
          id: 'test_video_no_url',
          videoDuration: const Duration(seconds: 5),
          mediaUrl: null,
        );

        final meta = await preprocessor.processVideo(asset);

        expect(meta, isNull, reason: 'getMediaUrl 返回 null 时应跳过视频');

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('视频提取失败 → 黑占位缩略图+kind=video 仍创建', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_fail_');
      try {
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        // extractor 返回空列表（提取失败）
        final extractor = FakeVideoKeyframeExtractor([]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        final asset = FakeAssetEntity(
          id: 'test_video_fail',
          videoDuration: const Duration(seconds: 3),
          mediaUrl: 'file:///fake/video.mp4',
        );

        final meta = await preprocessor.processVideo(asset);

        // 提取失败时仍返回有效 meta（黑占位）
        expect(meta, isNotNull);
        expect(meta!.kind, equals('video'));
        expect(meta.durationMs, equals(3000), reason: '即使提取失败，duration 仍应正确提取');
        expect(meta.thumbPath, contains('_black.jpg'), reason: '提取失败时应使用黑占位缩略图');

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('关键帧提取失败+平台缩略图可用 → 使用 _thumb.jpg 而非 _black.jpg', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_platform_thumb_');
      try {
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        // extractor 返回空列表（提取失败）
        final extractor = FakeVideoKeyframeExtractor([]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        // 平台缩略图返回有效字节
        final platformThumbBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]); // minimal JPEG
        final asset = FakeAssetEntity(
          id: 'test_video_platform_thumb',
          videoDuration: const Duration(seconds: 10),
          mediaUrl: 'file:///fake/video.mp4',
          thumbnailBytes: platformThumbBytes,
        );

        final meta = await preprocessor.processVideo(asset);

        expect(meta, isNotNull);
        expect(meta!.kind, equals('video'));
        expect(meta.thumbPath, endsWith('_thumb.jpg'),
            reason: '平台缩略图可用时应使用 _thumb.jpg 而非 _black.jpg');
        expect(meta.thumbPath, isNot(contains('_black.jpg')),
            reason: '不应回退到黑占位');

        // 验证文件确实写入
        expect(meta.thumbPath, isNotNull);
        expect(File(meta.thumbPath!).existsSync(), isTrue,
            reason: '缩略图文件应已写入磁盘');

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('关键帧提取失败+平台缩略图返回 null → 使用 _black.jpg', () async {
      final tmpDir = Directory.systemTemp.createTempSync('preprocessor_video_null_thumb_');
      try {
        final db = sqlite3.open('${tmpDir.path}/test.db');
        db.execute('''
          CREATE TABLE photo_meta (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            modality TEXT NOT NULL,
            time_source TEXT NOT NULL DEFAULT 'none',
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'image',
            duration_ms INTEGER
          )
        ''');
        final dao = PhotoMetaDao(db);
        final thumbsDir = Directory('${tmpDir.path}/thumbs')..createSync();

        // extractor 返回空列表（提取失败）
        final extractor = FakeVideoKeyframeExtractor([]);
        final preprocessor = Preprocessor(
          dao: dao,
          thumbsDir: thumbsDir,
          videoExtractor: extractor,
        );

        // 平台缩略图返回 null
        final asset = FakeAssetEntity(
          id: 'test_video_null_thumb',
          videoDuration: const Duration(seconds: 8),
          mediaUrl: 'file:///fake/video.mp4',
          thumbnailBytes: null,
        );

        final meta = await preprocessor.processVideo(asset);

        expect(meta, isNotNull);
        expect(meta!.kind, equals('video'));
        expect(meta.thumbPath, endsWith('_black.jpg'),
            reason: '平台缩略图不可用时应回退到黑占位');

        // 验证文件确实写入
        expect(meta.thumbPath, isNotNull);
        expect(File(meta.thumbPath!).existsSync(), isTrue,
            reason: '黑占位文件应已写入磁盘');

        db.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });
}