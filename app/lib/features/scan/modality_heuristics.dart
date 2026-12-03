import '../../core/config/app_config.dart';
import '../../domain/photo_meta.dart';

/// modality 三分类启发式（细化 §4.1：启发式先于 OCR，轻量规则优先）。
///
/// 依据（按优先级，命中即返回）：
/// 1. 目录/文件名匹配扫描件特征（CamScanner/扫描）→ document
/// 2. 目录/文件名匹配截图特征（screenshot/snapshot/截图…）→ screenshot
/// 3. 无 EXIF 拍摄时间 → screenshot（屏幕内容/下载保存图；
///    相机照片必写 DateTimeOriginal，此规则在 P0 测试集上区分度最高）
/// 4. 兜底 → photo
///
/// 已知局限（S4 三通道仲裁纠正）：下载进 Camera 目录的照片会被规则 3 误判；
/// 有 EXIF 时间的长截图可能漏判为 photo。
/// 目录/文件名关键词表（judgeModality/judgeMediaSource 共用）。
const List<String> _scanNameKeywords = ['camscanner', '扫描'];
const List<String> _screenshotNameKeywords = [
  'screenshot',
  'snapshot',
  'screen_shot',
  'screen shot',
  '截图',
  '长图',
];

MediaModality judgeModality({
  required String? dirName,
  required String? fileName,
  required bool hasExifTime,
}) {
  final hay = '${dirName ?? ''}/${fileName ?? ''}'.toLowerCase();

  if (_containsAny(hay, _scanNameKeywords)) {
    return MediaModality.document;
  }
  if (_containsAny(hay, _screenshotNameKeywords)) {
    return MediaModality.screenshot;
  }
  if (!hasExifTime) {
    return MediaModality.screenshot;
  }
  return MediaModality.photo;
}

/// 从 MediaStore relativePath（如 `DCIM/Camera`、`Pictures/Screenshots`）
/// 提取顶级子目录名，对齐 P0 manifest.csv 的 dir_name 口径
/// （P0 以「我的DCIM」为根，即设备 /sdcard/DCIM 下的第一级）。
///
/// - `DCIM/Camera` → `Camera`
/// - `DCIM`（根目录散图）→ `''`（P0 口径为空串）
/// - `null` → `null`（无目录信息）
String? topDirName(String? relativePath) {
  if (relativePath == null) return null;
  final parts =
      relativePath.split('/').where((s) => s.isNotEmpty).toList();
  if (parts.isEmpty) return '';
  // 剥掉首段存储根（DCIM/Pictures 等）；根目录直接放文件 → 空串。
  if (parts.length == 1) return '';
  return parts[1];
}

bool _containsAny(String hay, List<String> needles) =>
    needles.any(hay.contains);

/// 媒介判定（架构契约§二，2026-09-23）：EXIF+目录/文件名持久事实，
/// 可幂等重 derive。目录特征优先于 EXIF（Screenshots 目录即媒介事实）。
MediaSource judgeMediaSource({
  required String? dirName,
  required String? fileName,
  required bool hasExifTime,
}) {
  final hay = '${dirName ?? ''}/${fileName ?? ''}'.toLowerCase();
  if (_containsAny(hay, _scanNameKeywords)) {
    return MediaSource.scan;
  }
  if (_containsAny(hay, _screenshotNameKeywords)) {
    return MediaSource.screenshot;
  }
  if (hasExifTime) return MediaSource.camera;
  return MediaSource.saved;
}

/// 内容域（架构契约§二）：文字是否主导。沿用 τ+块数护栏（p00514
/// 实据），勿为新字段发明新阈值。
bool textDominantOf({required double ocrDensity, required int nBlocks}) {
  return ocrDensity >= AppConfig.textDensityTau &&
      nBlocks >= AppConfig.textMinBlocks;
}

/// 派生 modality（架构契约§二派生规则，**兼容层**）：展示用三分，
/// 语义精确性由大类终审（arbiter 锚加权）兜底。拍摄媒介+文字=纸文档
/// （A 病例形态）；保存媒介+文字=屏摄文字（锚 tag=1 时大类终审纠正为
/// 文档票据）。
MediaModality deriveModality({
  required MediaSource source,
  required bool textDominant,
}) {
  if (source == MediaSource.scan) return MediaModality.document;
  if (textDominant) {
    return source == MediaSource.camera
        ? MediaModality.document
        : MediaModality.screenshot;
  }
  return source == MediaSource.screenshot
      ? MediaModality.screenshot
      : MediaModality.photo;
}
