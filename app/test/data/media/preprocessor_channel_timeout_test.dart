// 扫描鲁棒回归（#62）：process()/processVideo() 里的平台通道等待
// （asset.file / originBytes / getMediaUrl / extractKeyframes /
// thumbnailDataWithSize / 压缩插件）原本无界——单个资产的平台通道
// future 永不完成（native 死锁 / MediaStore 停滞）会把整库扫描冻结
// （scanner 的取消检查点永远到不了，只能杀进程）。
//
// 修法=每次平台通道等待加 [Preprocessor.channelTimeout] 上限，超时抛
// TimeoutException：process() 直接上抛（scanner 既有单项 catch 计 skip），
// processVideo() 走既有 catch-all 返 null 跳过。扫描得以继续，取消检查点
// 可达。
//
// 永不完成的 future 用未 complete 的 Completer 模拟（与真实 native 死锁
// 同形）；注入 50ms 超时使测试毫秒级完成，若回归为无界等待则按测试
// 自身 10s timeout 失败。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;
import 'package:sqlite3/sqlite3.dart';

import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/data/media/video_keyframe_extractor.dart';

/// 平台通道永不完成的假资产（模拟 native 死锁/MediaStore 停滞）。
/// [hangFile]/[hangOriginBytes]/[hangMediaUrl]/[hangThumbnail] 分别
/// 控制四个等待点是否挂死。
class _HangAssetEntity implements AssetEntity {
  _HangAssetEntity(
    this.id, {
    this.hangFile = false,
    this.hangOriginBytes = false,
    this.hangMediaUrl = false,
    this.hangThumbnail = false,
    this.nullFile = false,
    this.mediaUrl,
  });

  @override
  final String id;

  // processVideo 流程会读的成员：显式实现，避免 noSuchMethod 干扰
  // 挂死点定位（videoDuration 在空关键帧分支前读取）。
  @override
  int get width => 1920;

  @override
  int get height => 1080;

  @override
  Duration get videoDuration => const Duration(seconds: 5);

  // #167 后 processVideo 会读的内容派生成员：黑占位分支也会走到，
  // 显式补默认值避免 noSuchMethod 炸进 catch-all 干扰挂死点定位。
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

  final bool hangFile;
  final bool hangOriginBytes;
  final bool hangMediaUrl;
  final bool hangThumbnail;

  /// file 立即返 null（走 originBytes 回退路径）。
  final bool nullFile;

  /// getMediaUrl 立即返回的有效 uri（不挂时）。
  final String? mediaUrl;

  // 未 complete 的 Completer = 永不完成的 future。
  static final Completer<File?> _neverFile = Completer<File?>();
  static final Completer<Uint8List?> _neverBytes = Completer<Uint8List?>();
  static final Completer<String?> _neverUrl = Completer<String?>();
  static final Completer<Uint8List?> _neverThumb = Completer<Uint8List?>();

  @override
  Future<File?> get file {
    if (hangFile) return _neverFile.future;
    if (nullFile) return Future<File?>.value(null);
    throw StateError('本用例未预期读取 file');
  }

  @override
  Future<Uint8List?> get originBytes {
    if (hangOriginBytes) return _neverBytes.future;
    throw StateError('本用例未预期读取 originBytes');
  }

  @override
  Future<String?> getMediaUrl(
          {PMProgressHandler? progressHandler, PMCancelToken? cancelToken}) {
    if (hangMediaUrl) return _neverUrl.future;
    if (mediaUrl != null) return Future<String?>.value(mediaUrl);
    throw StateError('本用例未预期读取 getMediaUrl');
  }

  @override
  Future<Uint8List?> thumbnailDataWithSize(ThumbnailSize size,
      {ThumbnailFormat format = ThumbnailFormat.jpeg,
      int quality = 100,
      PMProgressHandler? progressHandler,
      PMCancelToken? cancelToken,
      int frame = 0}) {
    if (hangThumbnail) return _neverThumb.future;
    throw StateError('本用例未预期读取 thumbnailDataWithSize');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 假提取器：[hang] 时 extractKeyframes 永不完成，否则立即返回空列表
/// （触发 processVideo 的平台缩略图回退路径）。
class _HangKeyframeExtractor implements VideoKeyframeExtractor {
  static final Completer<List<String>> _never = Completer<List<String>>();

  _HangKeyframeExtractor({this.hang = true});

  /// true=挂死；false=立即返空列表。
  final bool hang;

  @override
  Directory get cacheDir => throw UnimplementedError('本用例不读 cacheDir');

  @override
  Future<List<String>> extractKeyframes({
    required String assetId,
    required String uri,
    int maxK = 8,
  }) =>
      hang ? _never.future : Future<List<String>>.value(const []);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late PhotoMetaDao dao;
  late Directory thumbsDir;

  setUp(() {
    db = sqlite3.openInMemory();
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
    dao = PhotoMetaDao(db);
    thumbsDir = Directory.systemTemp.createTempSync('preproc_timeout_');
  });

  tearDown(() {
    db.close();
    thumbsDir.deleteSync(recursive: true);
  });

  Preprocessor makePreprocessor({VideoKeyframeExtractor? extractor}) =>
      Preprocessor(
        dao: dao,
        thumbsDir: thumbsDir,
        videoExtractor: extractor,
        channelTimeout: const Duration(milliseconds: 50),
      );

  test('process: asset.file 挂死 → 50ms 内抛 TimeoutException（扫描不再冻结）',
      timeout: Timeout(Duration(seconds: 10)), () async {
    final pre = makePreprocessor();
    final sw = Stopwatch()..start();
    await expectLater(
      pre.process(_HangAssetEntity('a_hang_file', hangFile: true)),
      throwsA(isA<TimeoutException>()),
    );
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(5000),
        reason: '单资产超时必须在毫秒级抛出，而非无限等待');
  });

  test('process: file=null 时 originBytes 挂死 → 抛 TimeoutException',
      timeout: Timeout(Duration(seconds: 10)), () async {
    final pre = makePreprocessor();
    await expectLater(
      pre.process(_HangAssetEntity('a_hang_origin',
          nullFile: true, hangOriginBytes: true)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('processVideo: getMediaUrl 挂死 → 走 catch-all 返 null 跳过',
      timeout: Timeout(Duration(seconds: 10)), () async {
    final pre = makePreprocessor(extractor: _HangKeyframeExtractor());
    final sw = Stopwatch()..start();
    final meta = await pre
        .processVideo(_HangAssetEntity('v_hang_url', hangMediaUrl: true));
    sw.stop();
    expect(meta, isNull, reason: '超时按跳过处理，扫描继续');
    expect(sw.elapsedMilliseconds, lessThan(5000));
  });

  test('processVideo: getMediaUrl 正常 + extractKeyframes 挂死 → 返 null',
      timeout: Timeout(Duration(seconds: 10)), () async {
    final asset = _HangAssetEntity('v_hang_kf',
        mediaUrl: 'file:///fake/video.mp4');
    final pre = makePreprocessor(extractor: _HangKeyframeExtractor());
    final sw = Stopwatch()..start();
    final meta = await pre.processVideo(asset);
    sw.stop();
    expect(meta, isNull, reason: '关键帧提取挂死时超时跳过该视频');
    expect(sw.elapsedMilliseconds, lessThan(5000));
  });

  test('processVideo: 关键帧为空时平台缩略图挂死 → 超时视同缩略图失败，黑占位行仍创建',
      timeout: Timeout(Duration(seconds: 10)), () async {
    final asset = _HangAssetEntity('v_hang_thumb',
        mediaUrl: 'file:///fake/video.mp4', hangThumbnail: true);
    final pre =
        makePreprocessor(extractor: _HangKeyframeExtractor(hang: false));
    final sw = Stopwatch()..start();
    final meta = await pre.processVideo(asset);
    sw.stop();
    // 契约：该等待点的超时走既有「缩略图失败→黑占位」catch，行仍创建；
    // 关键是没有超时上限时整个 await 会永不完成（扫描冻结）。
    expect(meta, isNotNull, reason: '超时视同缩略图失败，黑占位行仍创建');
    expect(meta!.thumbPath, endsWith('_black.jpg'));
    expect(sw.elapsedMilliseconds, lessThan(5000),
        reason: '超时必须毫秒级返回，而非无限等待');
  });
}
