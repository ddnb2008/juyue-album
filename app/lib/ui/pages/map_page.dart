import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:latlong2/latlong.dart';

import '../../domain/photo_meta.dart';
import '../../features/local_mode/active_mode.dart';
import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../widgets/photo_image.dart';
import 'geo_converter.dart';
import 'map_tile_source.dart';

/// 单张瓦片加载失败时的透明替代图（1×1 PNG，零新依赖）。
/// 字节来自 flutter_map 7.0.2 TileProvider.transparentImage，已验证可解码。
final ImageProvider<Object> kTransparentTileImage =
    MemoryImage(Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]));

/// 地图页（F6）：显示所有带 GPS 的照片为圆形缩略图标记，tap 标记进详情。
///
/// 三态：瓦片正常 = 底图 + 标记；瓦片全败 = 提示覆盖层 + 标记仍可见；
/// 无 GPS 照片 = 空态文案 + 来源解释。
class MapPage extends ConsumerWidget {
  const MapPage({super.key, this.tileProvider});

  final TileProvider? tileProvider;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dbAsync = ref.watch(appDatabaseProvider);
    return dbAsync.when(
      loading: () => const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      ),
      error: (e, _) {
        // B1 批：裸异常不上屏，改友好文案；原文进 logcat。
        debugPrint('[map] 加载失败: $e');
        return Scaffold(
          appBar: AppBar(title: const Text('地图')),
          body: const Center(child: Text('地图加载失败，请返回重进')),
        );
      },
      data: (db) {
        final photos = db.photoMeta.listWithGps();
        if (photos.isEmpty) {
          return Scaffold(
            appBar: AppBar(title: const Text('地图')),
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '暂无带位置信息的照片',
                    style: Theme.of(context)
                        .textTheme
                        .bodyLarge
                        ?.copyWith(color: Colors.grey),
                  ),
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Text(
                      '照片的位置信息来自拍摄时的 GPS 信号，部分相机或截图不含位置',
                      textAlign: TextAlign.center,
                      style: Theme.of(context)
                          .textTheme
                          .bodyMedium
                          ?.copyWith(color: Colors.grey),
                    ),
                  ),
                ],
              ),
            ),
          );
        }
        return _MapBody(photos: photos, tileProvider: tileProvider);
      },
    );
  }
}

class _MapBody extends StatefulWidget {
  const _MapBody({required this.photos, this.tileProvider});

  final List<PhotoMeta> photos;
  final TileProvider? tileProvider;

  @override
  State<_MapBody> createState() => _MapBodyState();
}

class _MapBodyState extends State<_MapBody> {
  int _tileFailCount = 0;
  int _tileSuccessCount = 0;

  /// M3（安全批次 2）：null=档位未读出（先不画瓦片，防本地档先发请求）；
  /// true=云端档；false=本地档——瓦片只在用户点「加载地图底图」后加载，仅本次页面。
  bool? _cloudMode;
  bool _loadTiles = false;

  @override
  void initState() {
    super.initState();
    ActiveModePrefs.current().then((m) {
      if (mounted) setState(() => _cloudMode = m == ActiveMode.cloud);
    });
  }

  bool get _tilesAllowed =>
      _cloudMode == true || (_cloudMode == false && _loadTiles);

  // 成功瓦片在 build 内被 tileBuilder 观察到（有失败覆盖层时可没有新帧），
  // 故不在此置 setState；失败计数与成功门控在下一次 build 时生效。
  bool get _showTileFailureOverlay =>
      tileFailureOverlayVisible(_tileFailCount, _tileSuccessCount);

  void _onTileError(TileImage tile, Object error, StackTrace? stackTrace) {
    if (!mounted) return;
    _tileFailCount++;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      // 瓦片在 build 阶段同步失败：本帧内 markNeedsBuild 违反框架契约，
      // 推迟到帧结束后再刷新覆盖层。
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  void _onTileBuilt(TileImage tile) {
    // tileBuilder runs inside build; a successfully loaded tile suppresses the
    // all-failed overlay without scheduling another build (which would loop).
    if (!tile.loadError && tile.loadFinishedAt != null) {
      _tileFailCount = 0;
      _tileSuccessCount++;
    }
  }

  @override
  Widget build(BuildContext context) {
    // GCJ02 点位只算一次：标记与视野适配共用同一列表。
    final points = widget.photos
        .map((m) => wgs84ToGcj02(LatLng(m.gpsLat!, m.gpsLng!)))
        .toList();

    final markers = <Marker>[
      for (final (i, m) in widget.photos.indexed)
        Marker(
          point: points[i],
          width: 48,
          height: 48,
          child: GestureDetector(
            onTap: () => context.push('/photo/${Uri.encodeComponent(m.id)}'),
            child: ClipOval(
              child: m.thumbPath != null
                  ? PhotoImage(path: m.thumbPath!, cacheWidth: 48)
                  : const Icon(Icons.image_not_supported, size: 32),
            ),
          ),
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text('地图（${widget.photos.length} 张）'),
      ),
      body: FlutterMap(
        options: MapOptions(
          // 视野自动框住全部照片聚集区（单张时钳到 maxZoom），
          // 不再固定大洲级 initialZoom 5.0。
          initialCameraFit: CameraFit.coordinates(
            coordinates: points,
            padding: const EdgeInsets.all(48),
            maxZoom: 14,
            minZoom: 3,
          ),
          // 栅格瓦片上标签无法保持正向，旋转手势对照片地图无用，禁用。
          interactionOptions: const InteractionOptions(
            flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
          ),
        ),
        children: [
          if (_tilesAllowed)
            TileLayer(
            urlTemplate: kAmapTileUrlTemplate,
            subdomains: kAmapSubdomains,
            userAgentPackageName: kUserAgentPackageName,
            tileProvider: widget.tileProvider,
            errorImage: kTransparentTileImage,
            errorTileCallback: _onTileError,
            tileBuilder: (context, tileWidget, tile) {
              _onTileBuilt(tile);
              return tileWidget;
            },
          ),
          if (_showTileFailureOverlay)
            const Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(color: Color(0xCCFFFFFF)),
              ),
            ),
          if (_showTileFailureOverlay)
            Positioned.fill(
              child: IgnorePointer(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Text(
                      '无网络，暂不显示地图底色',
                      textAlign: TextAlign.center,
                      style: Theme.of(context)
                          .textTheme
                          .bodyLarge
                          ?.copyWith(color: Colors.black87),
                    ),
                  ),
                ),
              ),
            ),
          MarkerLayer(markers: markers),
          // M3：本地档不自动加载第三方底图——底部一行说明 + 一键按需加载（仅本次页面）。
          if (_cloudMode == false && !_loadTiles)
            Positioned(
              left: 16,
              right: 16,
              bottom: 24,
              child: Material(
                color: Theme.of(context).colorScheme.surface,
                elevation: 4,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Row(
                    children: [
                      const Expanded(child: Text('本地模式不自动加载地图底图')),
                      TextButton(
                        onPressed: () => setState(() => _loadTiles = true),
                        child: const Text('加载地图底图（需联网）'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
