/// WGS-84 → GCJ-02 坐标转换（纯函数，零依赖）。
///
/// EXIF GPS 是 WGS-84；高德底图是 GCJ-02，直接落点会偏移约 500 米。
/// 算法 = Krasovsky 1940 椭球 + 公开的非线性偏移多项式。
library;

import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

const double _pi = 3.1415926535897932384626;
const double _a = 6378245.0;
const double _ee = 0.00669342162296594;

/// 粗略的中国范围判据：境外原样返回（境外无 GCJ-02 偏移）。
bool outOfChina(double longitude, double latitude) =>
    longitude < 72.004 ||
    longitude > 137.8347 ||
    latitude < 0.8293 ||
    latitude > 55.8271;

double _transformLat(double x, double y) {
  var ret = -100.0 +
      2.0 * x +
      3.0 * y +
      0.2 * y * y +
      0.1 * x * y +
      0.2 * math.sqrt(x.abs());
  ret += (20.0 * math.sin(6.0 * x * _pi) +
          20.0 * math.sin(2.0 * x * _pi)) *
      2.0 /
      3.0;
  ret += (20.0 * math.sin(y * _pi) +
          40.0 * math.sin(y / 3.0 * _pi)) *
      2.0 /
      3.0;
  ret += (160.0 * math.sin(y / 12.0 * _pi) +
          320.0 * math.sin(y * _pi / 30.0)) *
      2.0 /
      3.0;
  return ret;
}

double _transformLng(double x, double y) {
  var ret = 300.0 +
      x +
      2.0 * y +
      0.1 * x * x +
      0.1 * x * y +
      0.1 * math.sqrt(x.abs());
  ret += (20.0 * math.sin(6.0 * x * _pi) +
          20.0 * math.sin(2.0 * x * _pi)) *
      2.0 /
      3.0;
  ret += (20.0 * math.sin(x * _pi) +
          40.0 * math.sin(x / 3.0 * _pi)) *
      2.0 /
      3.0;
  ret += (150.0 * math.sin(x / 12.0 * _pi) +
          300.0 * math.sin(x / 30.0 * _pi)) *
      2.0 /
      3.0;
  return ret;
}

/// [wgs] 的 latitude/longitude 为 WGS-84；返回 GCJ-02 坐标。
/// 境外坐标保持原值，不对边界外输入做插值。
LatLng wgs84ToGcj02(LatLng wgs) {
  final lng = wgs.longitude;
  final lat = wgs.latitude;
  if (outOfChina(lng, lat)) return wgs;

  var dLat = _transformLat(lng - 105.0, lat - 35.0);
  var dLng = _transformLng(lng - 105.0, lat - 35.0);
  final radLat = lat / 180.0 * _pi;
  final magicSin = math.sin(radLat);
  final magic = 1 - _ee * magicSin * magicSin;
  final sqrtMagic = math.sqrt(magic);
  dLat = (dLat * 180.0) / ((_a * (1 - _ee)) / (magic * sqrtMagic) * _pi);
  dLng = (dLng * 180.0) / (_a / sqrtMagic * math.cos(radLat) * _pi);
  return LatLng(lat + dLat, lng + dLng);
}
