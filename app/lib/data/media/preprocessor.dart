import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart' hide PermissionState;

import '../../core/config/app_config.dart';
import '../../core/db/photo_meta_dao.dart';
import '../../core/utils/img_hash.dart';
import '../../core/utils/phash.dart';
import '../../domain/photo_meta.dart';
import '../../features/scan/modality_heuristics.dart';
import '../../features/scan/filename_time.dart';
import 'exif_reader.dart';
import 'video_keyframe_extractor.dart';

/// 源文件尺寸守卫（纯函数，T3 2026-10-26）：
/// 超过上限则不走 compressWithFile——插件 Kotlin 层 readBytes
/// 整文件进 ART Java 堆（growth limit 192MB），大文件会 OOM 崩进程。
bool sourceFileTooBigForCompress(int lengthBytes) =>
    lengthBytes > AppConfig.compressSourceCapBytes;

/// 单次平台通道等待上限（#62 扫描鲁棒）：asset.file / originBytes /
/// getMediaUrl / 关键帧提取 / 压缩插件等 native 等待在插件死锁、
/// MediaStore 停滞时可能永不完成——一个卡住的资产会冻结整库扫描
/// （scanner 的取消检查点永远到不了）。超时抛 TimeoutException 由
/// scanner 既有单项 catch 计 skip，扫描继续。
const Duration kAssetChannelTimeout = Duration(seconds: 30);

/// 单资产预处理管线（细化 §0.1 步骤 1-5，对齐 P0 data_scan/make_thumb 口径）：
///
/// 1. sha256（originBytes 一次读取，与 EXIF 提取共用字节）
/// 2. 字节级 EXIF（DateTimeOriginal/GPS，见 [readExifData] 说明）
/// 3. 缩略图：按内容复用（本资产重扫未变 / 同 sha 重复资产），否则生成
///    - 普通比例（h ≤ 2w）：长边 512 JPEG 保比例，落盘 `thumbs/{assetId}.jpg`
///    - 长图（h > 2w）：顶部 1:2 切片（512×1024），关键信息在上方（产品假设）
/// 4. pHash（从缩略图解码，DCT 64bit；复用命中时直接继承）
/// 5. modality 启发式 + 元数据组装
///
/// CPU 密集段（sha/EXIF/decode+DCT）走 [Isolate.run]，主 isolate 只做
/// 平台通道调用（originBytes/compress）与文件 IO。
///
/// 已接受的设计决策：
/// - D3: agent view_photos 对长图看到顶部切片——可读性优于全图模糊，另有 OCR/详情工具
/// - D4: 详情页加载瞬态 brief letterbox——原图即刻替换
/// - D5: 分享兜底可能分享切片——罕见路径，接受
class Preprocessor {
  Preprocessor({
    required this.dao,
    required this.thumbsDir,
    this.videoExtractor,
    this.channelTimeout = kAssetChannelTimeout,
  }) {
    if (!thumbsDir.existsSync()) {
      thumbsDir.createSync(recursive: true);
    }
  }

  /// 库访问（复用查询）与缩略图目录（落盘）。
  final PhotoMetaDao dao;
  final Directory thumbsDir;

  /// #163：外部清缓存（系统存储回收/用户清理）可能删掉 thumbs 目录——
  /// 构造期只建一次不够，写前重建，避免整轮缩略图写入全部抛
  /// FileSystemException 被 scanner 计成 skip（「扫描完成」但零缩略图）。
  void _ensureThumbsDir() {
    if (!thumbsDir.existsSync()) {
      thumbsDir.createSync(recursive: true);
    }
  }

  /// 视频关键帧提取器（可选，视频资产用）。
  final VideoKeyframeExtractor? videoExtractor;

  /// 单次平台通道等待上限（测试可注入小值；见 [kAssetChannelTimeout]）。
  final Duration channelTimeout;

  /// 平台通道等待加界：超时抛 [TimeoutException]。底层 future 无取消
  /// 通道（photo_manager/压缩插件），迟到的结果由 timeout 接管丢弃，
  /// 不产生未处理异步错误。
  Future<T> _bounded<T>(Future<T> future, String what) =>
      future.timeout(channelTimeout,
          onTimeout: () => throw TimeoutException('平台通道超时: $what'));

  /// 处理单个资产并组装 [PhotoMeta]（不入库，写库由 scanner 编排）。
  ///
  /// 抛异常（文件不可读等）由调用方捕获计入错误统计。
  Future<PhotoMeta> process(AssetEntity asset) async {
    // 内存根修（2026-09-17 真机三轮 OOM 的根因）：旧版 `asset.originBytes`
    // 把 3-12MB 原图整读进**主 isolate** LOS ×552 张——大对象空间永不
    // 整理，碎片化后（evacuation failed）任何 64KB+ 分配失败，enrich
    // 连文件流缓冲都拿不到。改为：sha/EXIF 在子 isolate 内**直读文件**
    // （原图字节只进子 isolate 堆，用完即焚，主堆只收结果元组）；
    // 缩略图走 compressWithFile(path)（native 侧读文件，不经 Dart 堆）。
    // asset.file 不可用时回退旧 originBytes 全读路径（罕见）。
    final assetFile = await _bounded(asset.file, 'file:${asset.id}');
    final hasFile = assetFile != null && assetFile.existsSync();
    Uint8List? originFallback;
    late final (String, ExifInfo) parsed;
    if (hasFile) {
      // #164：先 stat 后读——sha/EXIF 解析同样 readAsBytesSync 整读，
      // 超限文件在 isolate 堆里也是整文件进堆（T3 同源 OOM 面），守卫
      // 必须先于读取：超限抛 StateError 由 scanner 逐项 catch 计 skip，
      // 本轮跳过下轮重试，绝不整读大文件（缩略图 compress 路径不再到达，
      // 无需平台兜底）。
      if (sourceFileTooBigForCompress(assetFile.lengthSync())) {
        throw StateError('源文件过大，不全量读: ${asset.id}');
      }
      final path = assetFile.path;
      parsed = await Isolate.run(() => parseFile(path));
    } else {
      originFallback =
          await _bounded(asset.originBytes, 'originBytes:${asset.id}');
      if (originFallback == null || originFallback.isEmpty) {
        throw StateError('读取原图字节失败: ${asset.id}');
      }
      // #164：originBytes 回退路径同样守上限——AssetEntity 无文件大小
      // stat API（平台通道直吐整段字节，读前无法预检），只能在读后、
      // 喂给 sha/isolate 拷贝/压缩链之前拦下。
      if (sourceFileTooBigForCompress(originFallback.length)) {
        throw StateError('源字节过大: ${asset.id}');
      }
      final bytes = originFallback;
      parsed = await Isolate.run(() => _parseOrigin(bytes));
    }
    final (sha, exif) = parsed;

    // 3. 缩略图（先查复用，再决定是否生成——顺序保证首扫也会计算 pHash）。
    //    宽高用 MediaStore 值（免费）——旧版在此用 img.decodeImage 解码
    //    全尺寸原图只为拿宽高，主线程 300-800ms/张是扫描卡顿的主犯。
    final reuse = _reuseFor(sha, asset.id);
    var thumbPath = reuse?.thumbPath;
    if (thumbPath == null || !File(thumbPath).existsSync()) {
      try {
        await _bounded(
            _writeThumb(asset.id, exif,
                srcW: asset.width,
                srcH: asset.height,
                filePath: hasFile ? assetFile.path : null,
                fallbackBytes: originFallback),
            'compressThumb:${asset.id}');
      } catch (_) {
        // HEIC 等：package:image 解码不了 → 平台缩略图通道兜底。
        // 长图的 top-crop 在此回退路径中被跳过（平台缩略图不保证裁切）。
        final fb = await _bounded(
            _platformThumbFallback(asset), 'platformThumb:${asset.id}');
        if (fb == null) rethrow;
        _ensureThumbsDir();
        await writeThumbAtomic(_thumbFile(asset.id), fb);
      }
      thumbPath = _thumbFile(asset.id).path;
    }

    // 4. pHash + dHash：复用命中直接继承（内容相同 → hash 相同），
    //    否则单次 isolate 内一次解码双算（旧版两次 Isolate.run 各自
    //    重新读文件+解码同一张缩略图，白付一倍解码成本）。
    var phash = reuse?.phash;
    var dhash = reuse?.dhash;
    if (phash == null || dhash == null) {
      final both = await _computeHashesFromThumb(thumbPath);
      phash ??= both.$1;
      dhash ??= both.$2;
    }

    // 5. 组装（宽高用 MediaStore 像素宽高，与 P0 Pillow size 同口径，
    // 不应用 orientation 旋转；orientation 存 MediaStore 度数 0/90/180/270）。
    final hasExifTime = exif.dateTimeOriginal != null;
    final fileName =
        asset.title ?? p.basename(asset.relativePath ?? asset.id);
    final fnTs = hasExifTime ? null : trustedFilenameTimeMs(fileName);
    final time = hasExifTime
        ? exif.dateTimeOriginal
        : (fnTs != null ? DateTime.fromMillisecondsSinceEpoch(fnTs) : asset.modifiedDateTime);
    final dir = topDirName(asset.relativePath);
    final (lat, lng) = _sanitizeGps(
      exif.lat ?? asset.latitude,
      exif.lng ?? asset.longitude,
    );

    return PhotoMeta(
      id: asset.id,
      path: asset.relativePath ?? asset.id,
      dirName: dir,
      fileName: fileName,
      sha256: sha,
      thumbPath: thumbPath,
      phash: phash,
      dhash: dhash,
      exifTime: time,
      timeSource: hasExifTime
          ? TimeSource.exif
          : (fnTs != null ? TimeSource.fnTs : TimeSource.mtime),
      gpsLat: lat,
      gpsLng: lng,
      width: asset.width,
      height: asset.height,
      orientation: asset.orientation,
      modality: judgeModality(
        dirName: dir,
        fileName: fileName,
        hasExifTime: hasExifTime,
      ),
      createdAt: DateTime.now(),
    );
  }

  /// 处理视频资产：抽关键帧 → 首帧作 thumb → 返 PhotoMeta kind='video'。
  ///
  /// 关键帧提取失败（返空列表）→ 黑占位缩略图 + kind='video' 行仍创建。
  /// getMediaUrl() 返 null → 跳过该视频（不入库），返回 null。
  /// 其余未预期失败（通道超时/解码异常等）→ 返回 null 跳过本轮（#326 与
  /// 实现一致：scanner 计 skip 且 seen 照记，下次全量扫描自动重试）。
  Future<PhotoMeta?> processVideo(AssetEntity asset) async {
    final extractor = videoExtractor;
    if (extractor == null) {
      debugPrint('[preprocessor] video skip: extractor 未注入');
      return null;
    }

    try {
      // 验证 photo_manager 3.12 API：getMediaUrl() 存在且返 String?
      final mediaUrl =
          await _bounded(asset.getMediaUrl(), 'getMediaUrl:${asset.id}');
      if (mediaUrl == null || mediaUrl.isEmpty) {
        debugPrint('[preprocessor] video getMediaUrl failed: ${asset.id}');
        return null;
      }
      final uri = mediaUrl;

      final keyframePaths = await _bounded(
        extractor.extractKeyframes(
          assetId: asset.id,
          uri: uri,
          maxK: 8,
        ),
        'extractKeyframes:${asset.id}',
      );

      // 提取视频时长（AssetEntity.videoDuration 是 Duration）
      final videoDuration = asset.videoDuration;
      final durationMs = videoDuration.inMilliseconds > 0
          ? videoDuration.inMilliseconds
          : null;

      // #167：视频行同样落内容派生列（与 process() 同源同口径）——此前两
      // 个构造点全部缺省，重扫 upsert 会把既有 exif_time/file_name 等清空，
      // 且所有视频永久落「未知时间」桶、无法按目录/文件名寻址。
      final fileName =
          asset.title ?? p.basename(asset.relativePath ?? asset.id);
      final dir = topDirName(asset.relativePath);
      final (lat, lng) = _sanitizeGps(asset.latitude, asset.longitude);
      // modifiedDateTime 非空（photo_manager 3.12），mtime 语义与 process() 兜底一致。
      final mtime = asset.modifiedDateTime;

      if (keyframePaths.isEmpty) {
        // 关键帧提取失败：先尝试平台缩略图，再退回黑占位
        String thumbPath;
        try {
          final platformBytes = await _bounded(
              asset.thumbnailDataWithSize(
                  const ThumbnailSize(512, 512), quality: 85),
              'videoThumb:${asset.id}');
          if (platformBytes != null && platformBytes.isNotEmpty) {
            thumbPath = '${thumbsDir.path}/video_${asset.id}_thumb.jpg';
            await File(thumbPath).writeAsBytes(platformBytes, flush: true);
          } else {
            final blackThumb = _generateBlackThumb();
            thumbPath = '${thumbsDir.path}/video_${asset.id}_black.jpg';
            await File(thumbPath).writeAsBytes(blackThumb, flush: true);
          }
        } catch (_) {
          final blackThumb = _generateBlackThumb();
          thumbPath = '${thumbsDir.path}/video_${asset.id}_black.jpg';
          await File(thumbPath).writeAsBytes(blackThumb, flush: true);
        }

        return PhotoMeta(
          id: asset.id,
          path: asset.id, // video 无真实 path
          sha256: 'video:${asset.id}', // 唯一标识防 dedup 碰撞
          modality: MediaModality.photo, // 占位
          kind: 'video',
          thumbPath: thumbPath,
          width: asset.width,
          height: asset.height,
          dirName: dir,
          fileName: fileName,
          exifTime: mtime,
          timeSource: TimeSource.mtime,
          gpsLat: lat,
          gpsLng: lng,
          orientation: asset.orientation,
          createdAt: DateTime.now(),
          durationMs: durationMs,
        );
      }

      final firstKeyframe = keyframePaths.first;

      // 算首帧 pHash（入库用）
      final firstBytes = await File(firstKeyframe).readAsBytes();
      final firstImg = img.decodeImage(firstBytes);
      final phash = firstImg != null ? computePhash(firstImg) : null;

      return PhotoMeta(
        id: asset.id,
        path: asset.id,
        sha256: 'video:${asset.id}', // 唯一标识防 dedup 碰撞
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: firstKeyframe,
        phash: phash,
        width: asset.width,
        height: asset.height,
        dirName: dir,
        fileName: fileName,
        exifTime: mtime,
        timeSource: TimeSource.mtime,
        gpsLat: lat,
        gpsLng: lng,
        orientation: asset.orientation,
        createdAt: DateTime.now(),
        durationMs: durationMs,
      );
    } catch (e) {
      debugPrint('[preprocessor] video process fail: ${asset.id} $e');
      return null;
    }
  }

  /// 生成黑占位缩略图（512×512 黑图 JPEG）。
  Uint8List _generateBlackThumb() {
    final black = img.Image(width: 512, height: 512);
    return Uint8List.fromList(img.encodeJpg(black, quality: 85));
  }

  /// 按内容找可复用的缩略图/pHash：
  /// 1. 本资产已有行且 sha 未变（重扫，内容未变）→ 复用自身；
  /// 2. 同 sha 的其他行（Alipay 重复对等内容级去重）→ 复用其 thumb 与 pHash。
  ///
  /// 复用行的软删状态不影响——pHash/thumb 只依赖内容。
  PhotoMeta? _reuseFor(String sha, String assetId) {
    final own = dao.findById(assetId);
    if (own != null && own.sha256 == sha) return own;
    final dupId = dao.findIdBySha256(sha);
    return dupId == null ? null : dao.findById(dupId);
  }

  /// sha256 + EXIF（[Isolate.run] 入口，纯计算无平台依赖）。
  static Future<(String, ExifInfo)> _parseOrigin(Uint8List bytes) async {
    final sha = sha256.convert(bytes).toString();
    final exif = await readExifData(bytes);
    return (sha, exif);
  }

  /// sha256 + EXIF：子 isolate 内直读文件（主堆零原图字节，见
  /// [process] 内存根修注释）。与 originBytes 同源同口径（直接路径
  /// 读共享媒体文件在 READ_MEDIA 权限下可用，enrich 上传已实证）。
  /// #164：先 stat 后读——超限文件抛 StateError，绝不 readAsBytesSync
  /// 整读进 isolate 堆（公开静态以便测试锁「超大文件不整读」顺序）。
  static Future<(String, ExifInfo)> parseFile(String path) async {
    final f = File(path);
    if (sourceFileTooBigForCompress(f.lengthSync())) {
      throw StateError('源文件过大，不全量读: $path');
    }
    final bytes = f.readAsBytesSync();
    final sha = sha256.convert(bytes).toString();
    final exif = await readExifData(bytes);
    return (sha, exif);
  }

  /// HEIC 等 package:image 不支持的格式：originBytes 解码失败时退
  /// 回 photo_manager 缩略图通道（平台解码器支持 HEIC）。
  Future<Uint8List?> _platformThumbFallback(AssetEntity asset) async {
    try {
      final f = await asset.thumbnailDataWithSize(
          const ThumbnailSize(512, 512), quality: 85);
      return f;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeThumb(
    String assetId, ExifInfo exif, {
    int srcW = 0,
    int srcH = 0,
    String? filePath,
    Uint8List? fallbackBytes,
  }) async {
    final w = srcW, h = srcH;
    if (w <= 0 || h <= 0) {
      throw StateError('MediaStore 宽高不可用: $assetId');
    }
    _ensureThumbsDir();

    // T3 (2026-10-26): 大文件守卫——源文件过大时抛走 compressWithFile，
    // 让外层 catch 接住并走 _platformThumbFallback（平台缩略图通道）
    if (filePath != null && sourceFileTooBigForCompress(File(filePath).lengthSync())) {
      throw StateError('源文件过大，走平台缩略图兜底: $assetId');
    }
    // #164：originBytes 回退路径同样守上限——compressWithList 会把整段
    // 字节再拷一份过平台通道，超大字节同样 OOM。
    if (fallbackBytes != null &&
        sourceFileTooBigForCompress(fallbackBytes.length)) {
      throw StateError('源字节过大，走平台缩略图兜底: $assetId');
    }

    // 长图（h > 2w）：顶部 1:2 切片缩略图
    if (h > 2 * w) {
      await writeTallTopCropThumb(
        assetId: assetId,
        exif: exif,
        srcW: w,
        srcH: h,
        filePath: filePath,
        fallbackBytes: fallbackBytes,
        thumbsDir: thumbsDir,
      );
      return;
    }

    // 普通比例（h ≤ 2w）：长边 512 保比例
    final scale = 512 / (w >= h ? w : h);
    final tw = scale >= 1 ? w : (w * scale).round();
    final th = scale >= 1 ? h : (h * scale).round();
    final Uint8List? compressed = filePath != null
        ? await FlutterImageCompress.compressWithFile(
            filePath,
            minWidth: tw,
            minHeight: th,
            quality: 85,
            format: CompressFormat.jpeg,
          )
        : fallbackBytes == null
            ? null
            : await FlutterImageCompress.compressWithList(
                fallbackBytes,
                minWidth: tw,
                minHeight: th,
                quality: 85,
                format: CompressFormat.jpeg,
              );
    if (compressed == null || compressed.isEmpty) {
      throw StateError('缩略图压缩失败: $assetId');
    }
    var thumbBytes = compressed;
    final orient = exif.orientation ?? 1;
    if (orient != 1) {
      final rotated = await bakeOrientationJpg(thumbBytes, orient);
      if (rotated != null) thumbBytes = rotated;
    }
    await writeThumbAtomic(_thumbFile(assetId), thumbBytes);
  }

  /// 从既有缩略图字节一次解码双算 pHash+dHash（isolate 内）。
  /// 无缩略图/解码失败 → (null, null)。
  Future<(int?, int?)> _computeHashesFromThumb(String path) async {
    final file = File(path);
    if (!file.existsSync()) return (null, null);
    final thumbBytes = await file.readAsBytes();
    return Isolate.run(() {
      final decoded = img.decodeImage(thumbBytes);
      if (decoded == null) return (null, null);
      return (computePhash(decoded), computeDhash(decoded));
    });
  }

  /// MediaStore 无 GPS 时可能返回 (0.0, 0.0) 而非 null（测试集位于北纬
  /// 39-40°，坐标 0 无合法样本）；清零避免与 P0 的 GPS 空值口径冲突。
  (double?, double?) _sanitizeGps(double? lat, double? lng) {
    if (lat == 0 && lng == 0) return (null, null);
    return (lat, lng);
  }

  File _thumbFile(String assetId) =>
      File(p.join(thumbsDir.path, '$assetId.jpg'));
}

/// 缩略图原子落盘（#165）：先写 `.tmp` 再 rename。直接 writeAsBytes 中途
/// 被打断（磁盘满/进程死）会留下半截文件——existsSync 复用判据把半截文件
/// 当有效缩略图，永久跳过重生成（截断图 + 空 hash 无法自愈）。写失败清掉
/// `.tmp` 残留后原样 rethrow。
Future<void> writeThumbAtomic(File target, Uint8List bytes) async {
  final tmp = File('${target.path}.tmp');
  try {
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target.path);
  } catch (_) {
    if (tmp.existsSync()) tmp.deleteSync();
    rethrow;
  }
}

/// 长图顶部切片缩略图生成（共享 helper，L2 迁移必须复用此函数）。
///
/// 对 height > 2*width 的源图，裁切顶部 (0,0,width,2*width) 矩形，
/// 再缩至 512 宽 → 产物 512×1024 JPEG（质量 85）。
///
/// 关键信息在长截图顶部（产品假设），此策略提升网格/瀑布瓦片可读性。
///
/// 输入参数：
/// - [assetId]: 缩略图文件名前缀（写至 `thumbsDir/$assetId.jpg`）
/// - [exif]: EXIF 元数据（含 orientation）
/// - [srcW], [srcH]: 源图宽高（须满足 h > 2*w，否则行为未定义）
/// - [filePath]: 源图文件路径（优先使用，native 解码）
/// - [fallbackBytes]: 源图字节（无路径时回退，罕见）
/// - [thumbsDir]: 缩略图目录
///
/// 不持有数据库写操作——调用方负责 DB 更新。
Future<void> writeTallTopCropThumb({
  required String assetId,
  required ExifInfo exif,
  required int srcW,
  required int srcH,
  String? filePath,
  Uint8List? fallbackBytes,
  required Directory thumbsDir,
}) async {
  final w = srcW, h = srcH;
  if (w <= 0 || h <= 0) {
    throw StateError('MediaStore 宽高不可用: $assetId');
  }
  if (h <= 2 * w) {
    throw ArgumentError('writeTallTopCropThumb 仅用于长图（h > 2w），当前: ${w}x$h');
  }

  // #358：公开 helper 自带同款尺寸守卫——外部/迁移调用不经过 _writeThumb
  // 的前置检查，大文件直压会在插件 Kotlin 堆 OOM（T3 同口径：抛给上层走
  // 平台缩略图兜底）。
  if (filePath != null &&
      sourceFileTooBigForCompress(File(filePath).lengthSync())) {
    throw StateError('源文件过大，走平台缩略图兜底: $assetId');
  }
  if (fallbackBytes != null &&
      sourceFileTooBigForCompress(fallbackBytes.length)) {
    throw StateError('源字节过大，走平台缩略图兜底: $assetId');
  }
  if (!thumbsDir.existsSync()) {
    thumbsDir.createSync(recursive: true); // #163：写前重建
  }

  final targetW = 512;
  final targetH = 1024;

  // Stage 1: 缩至目标尺寸（使用平台压缩器）
  final Uint8List? scaled = filePath != null
      ? await FlutterImageCompress.compressWithFile(
          filePath,
          minWidth: targetW,
          minHeight: targetH,
          quality: 85,
          format: CompressFormat.jpeg,
        )
      : fallbackBytes == null
          ? null
          : await FlutterImageCompress.compressWithList(
              fallbackBytes,
              minWidth: targetW,
              minHeight: targetH,
              quality: 85,
              format: CompressFormat.jpeg,
            );

  if (scaled == null || scaled.isEmpty) {
    throw StateError('缩略图压缩失败: $assetId');
  }

  // Stage 2: 裁切顶部并应用 orientation
  final thumbBytes = await tallTopCropThumbFromScaled(
    scaled: scaled,
    targetW: targetW,
    targetH: targetH,
    orientation: exif.orientation ?? 1,
  );

  final thumbFile = File(p.join(thumbsDir.path, '$assetId.jpg'));
  await writeThumbAtomic(thumbFile, thumbBytes);
}

/// 从已缩放的图像字节生成顶部切片缩略图（内部实现，L1/L2 共享）。
///
/// 输入：已缩放到 targetW×targetH 或更小的图像字节。
/// 输出：裁切顶部 1:2 区域后的 JPEG 字节（512×1024），含 orientation 旋转。
Future<Uint8List> tallTopCropThumbFromScaled({
  required Uint8List scaled,
  required int targetW,
  required int targetH,
  required int orientation,
}) async {
  final cropped = await Isolate.run(() {
    final decoded = img.decodeImage(scaled);
    if (decoded == null) return null;

    final actualH = decoded.height;
    if (actualH <= targetH) {
      // 已是或短于目标高度，无需裁切
      return img.encodeJpg(decoded, quality: 85);
    }

    final croppedImg = img.copyCrop(decoded, x: 0, y: 0, width: targetW, height: targetH);
    return img.encodeJpg(croppedImg, quality: 85);
  });

  if (cropped == null) {
    throw StateError('长图裁切失败');
  }

  var thumbBytes = Uint8List.fromList(cropped);

  // 应用 EXIF Orientation
  if (orientation != 1) {
    final rotated = await bakeOrientationJpg(thumbBytes, orientation);
    if (rotated != null) thumbBytes = rotated;
  }

  return thumbBytes;
}

/// EXIF orientation 烘焙（T28 2026-11-08：两处缩略图路径逐字重复的
/// decode→orientation→bakeOrientation→encodeJpg Isolate 块合一）。
/// 编码参数恒 quality 85；解码失败返 null（调用方保持原字节不旋转）。
Future<Uint8List?> bakeOrientationJpg(Uint8List src, int orientation) async {
  final rotated = await Isolate.run(() {
    final d = img.decodeImage(src);
    if (d == null) return null;
    d.exif.imageIfd.orientation = orientation;
    return img.encodeJpg(img.bakeOrientation(d), quality: 85);
  });
  return rotated == null ? null : Uint8List.fromList(rotated);
}
