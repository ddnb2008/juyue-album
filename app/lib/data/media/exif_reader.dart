import 'package:exif/exif.dart';

/// 字节级 EXIF 提取结果（对齐 P0 data_scan.py：DateTimeOriginal + GPS 十进制）。
class ExifInfo {
  const ExifInfo({this.dateTimeOriginal, this.lat, this.lng, this.orientation});

  /// EXIF DateTimeOriginal（无时区的本地时间，与 P0 Pillow 口径一致）。
  final DateTime? dateTimeOriginal;

  /// GPS 十进制度（P0 口径 round 6）。
  final double? lat;
  final double? lng;

  /// EXIF Orientation 1-8（2026-09-09 判官误判修复：P0 make_thumb 用
  /// exif_transpose 把竖拍图旋转成显示向再存；android 旧缩略图未旋转，
  /// 竖图以 90° 躺倒的像素进判官/嵌入 → 视觉通道系统性畸变）。
  final int? orientation;
}

/// 从图片原始字节读 EXIF（JPEG 完整支持；HEIC 支持不完整——测试集无 HEIC，
/// 失败/缺失一律返回空 [ExifInfo]，不抛异常）。
///
/// 为何不用 photo_manager 字段直读：MediaStore DATE_TAKEN 无 EXIF 时
/// 会回填文件时间，与 P0「exif_src=exif 仅当 DateTimeOriginal 存在」口径
/// 不一致；字节级读取保证与 Pillow 同源。
Future<ExifInfo> readExifData(List<int> bytes) async {
  try {
    final tags = await readExifFromBytes(bytes);
    if (tags.isEmpty) return const ExifInfo();

    return ExifInfo(
      orientation: _parseOrientation(tags['Image Orientation']?.printable),
      dateTimeOriginal: _parseTime(tags['EXIF DateTimeOriginal']?.printable),
      lat: _gpsToDecimal(
        tags['GPS GPSLatitude'],
        tags['GPS GPSLatitudeRef']?.printable,
      ),
      lng: _gpsToDecimal(
        tags['GPS GPSLongitude'],
        tags['GPS GPSLongitudeRef']?.printable,
      ),
    );
  } catch (_) {
    return const ExifInfo();
  }
}

/// EXIF 时间格式固定为 `yyyy:MM:dd HH:mm:ss`（可能带子秒尾巴）。
DateTime? _parseTime(String? printable) {
  if (printable == null || printable.length < 19) return null;
  final normalized = printable.substring(0, 10).replaceAll(':', '-') +
      printable.substring(10, 19);
  return DateTime.tryParse(normalized);
}

/// EXIF Orientation printable 形如 "6" 或 "6 - 90 CW"，取首个 1-8。
int? _parseOrientation(String? raw) {
  if (raw == null) return null;
  final m = RegExp(r'^\s*([1-8])').firstMatch(raw);
  return m == null ? null : int.parse(m.group(1)!);
}

/// `(deg, min, sec) + ref(N/S/E/W)` → 十进制（对齐 P0 _gps_to_dec）。
double? _gpsToDecimal(IfdTag? tag, String? ref) {
  final values = tag?.values;
  if (values is! IfdRatios || values.ratios.length != 3) return null;

  final d = values.ratios[0].toDouble();
  final m = values.ratios[1].toDouble();
  final s = values.ratios[2].toDouble();

  var deg = d + m / 60 + s / 3600;
  if (ref == 'S' || ref == 'W') deg = -deg;
  return double.parse(deg.toStringAsFixed(6));
}

