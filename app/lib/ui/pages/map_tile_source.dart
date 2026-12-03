/// 地图瓦片源配置：高德 GCJ-02 底图，中国大陆可达。
///
/// 四个子域按 flutter_map 的 `{s}` 规则轮换；失败阈值取整屏瓦片在
/// zoom 5 + 2 圈 buffer 下的保守上界（R27 裁决），零成功才判为整层失败。
library;

const String kAmapTileUrlTemplate =
    'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';

const List<String> kAmapSubdomains = ['1', '2', '3', '4'];

const String kUserAgentPackageName = 'com.ddnb2008.juyue';

/// 连续这么多张瓦片失败且零张成功时，显示「无网络」覆盖层。
/// ponytail: 固定阈值，不随视口尺寸计算；超大屏/超高 buffer 时提前弹层，
/// 需要精确视口瓦片数时改由 MapCamera 计算。
const int kTileFailureOverlayThreshold = 8;

/// 失败计数达到阈值且本层零成功，才判定整层瓦片失败。
/// 任一瓦片成功即清零失败计数，弱网半失败不误报。
bool tileFailureOverlayVisible(int failCount, int successCount) =>
    failCount >= kTileFailureOverlayThreshold && successCount == 0;
