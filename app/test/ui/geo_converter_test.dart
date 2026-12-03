import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import 'package:juyue_album/ui/pages/geo_converter.dart';
import 'package:juyue_album/ui/pages/map_tile_source.dart';

void main() {
  group('瓦片源配置', () {
    test('高德 URL 模板含四个占位符且子域为四项', () {
      for (final placeholder in ['{x}', '{y}', '{z}', '{s}']) {
        expect(kAmapTileUrlTemplate.contains(placeholder), isTrue);
      }
      expect(kAmapTileUrlTemplate.contains('autonavi.com'), isTrue);
      expect(kAmapSubdomains, hasLength(4));
    });

    test('UA 包名非空且为中国可达的高德域名', () {
      expect(kUserAgentPackageName, isNotEmpty);
      expect(kUserAgentPackageName, 'com.ddnb2008.juyue');
      expect(kAmapTileUrlTemplate, startsWith('https://webrd0{s}.is.autonavi.com/'));
    });

    test('瓦片失败阈值为正整数', () {
      expect(kTileFailureOverlayThreshold, greaterThan(0));
    });

    test('失败门控：达阈值且零成功才弹层，任一成功即抑制', () {
      expect(
        tileFailureOverlayVisible(kTileFailureOverlayThreshold - 1, 0),
        isFalse,
      );
      expect(
        tileFailureOverlayVisible(kTileFailureOverlayThreshold, 0),
        isTrue,
      );
      expect(
        tileFailureOverlayVisible(kTileFailureOverlayThreshold + 3, 1),
        isFalse,
      );
    });
  });

  // 期望值由独立的 Python 复算得出（Krasovsky 1940 椭球 +
  // 公开的多项式，未读取本仓库 Dart 实现的输出）。±0.0002°≈20 米，
  // 比北京约 0.006° 的经度偏移小一个量级：no-op、偏移符号翻转、
  // 常数写错或单位错都会失败；同时够宽以容纳浮点与常数末位差异。
  group('WGS84→GCJ02 独立复算参考值', () {
    test('北京天安门', () {
      const wgs = LatLng(39.915, 116.404);
      final gcj = wgs84ToGcj02(wgs);
      expect(gcj.longitude, closeTo(116.410244499169380, 0.0002));
      expect(gcj.latitude, closeTo(39.916404281501642, 0.0002));
      // 负向控制：容差再宽也锁不住 no-op，单独断言偏移量才是真锁。
      // no-op 返回原值 → 偏移 0，不落 [0.005, 0.007]；符号翻转 → 负偏移。
      expect(gcj.longitude - wgs.longitude, inInclusiveRange(0.005, 0.007));
      expect(gcj.latitude - wgs.latitude, inInclusiveRange(0.001, 0.002));
    });

    test('上海外滩', () {
      const wgs = LatLng(31.2304, 121.4737);
      final gcj = wgs84ToGcj02(wgs);
      expect(gcj.longitude, closeTo(121.478223059276928, 0.0002));
      expect(gcj.latitude, closeTo(31.228457737577269, 0.0002));
      // 上海纬度偏移为负，单独的负向控制锁住方向与量级。
      expect(gcj.longitude - wgs.longitude, inInclusiveRange(0.004, 0.006));
      expect(gcj.latitude - wgs.latitude, inInclusiveRange(-0.003, -0.001));
    });

    test('北京另一坐标（计划 §5 T1 近似对）', () {
      const wgs = LatLng(39.9062, 116.3912);
      final gcj = wgs84ToGcj02(wgs);
      expect(gcj.longitude, closeTo(116.397440963332883, 0.0002));
      expect(gcj.latitude, closeTo(39.907601171313189, 0.0002));
      expect(gcj.longitude - wgs.longitude, inInclusiveRange(0.005, 0.007));
    });
  });

  group('境外与边界', () {
    test('纽约原样返回（outOfChina）', () {
      const wgs = LatLng(40.7128, -74.006);
      expect(wgs84ToGcj02(wgs), same(wgs));
      expect(outOfChina(-74.006, 40.7128), isTrue);
    });

    test('赤道与本初子午线原样返回', () {
      const zero = LatLng(0, 0);
      expect(wgs84ToGcj02(zero), same(zero));
    });

    test('经纬度极值不崩溃且原样返回', () {
      const northEast = LatLng(90, 180);
      const southWest = LatLng(-90, -180);
      expect(wgs84ToGcj02(northEast), same(northEast));
      expect(wgs84ToGcj02(southWest), same(southWest));
    });
  });
}
