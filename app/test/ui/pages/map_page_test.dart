import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/pages/map_page.dart';
import 'package:juyue_album/ui/pages/map_tile_source.dart';

/// Mock tile provider that returns immediately without network requests
class _MockTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    // Use a simple 1x1 transparent PNG
    return MemoryImage(Uint8List.fromList([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
      0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
      0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
      0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82
    ]));
  }
}

/// 每次解析都同步失败：flutter_map 在 didChangeDependencies 里调用
/// TileImage.load()，`ImageStreamCompleter.addListener` 立即转交错误，
/// 回调因此落在 build 作用域尚未关闭的阶段。
class _SynchronousFailingImage extends ImageProvider<_SynchronousFailingImage> {
  const _SynchronousFailingImage(this.coordinates);

  final TileCoordinates coordinates;

  @override
  Future<_SynchronousFailingImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_SynchronousFailingImage>(this);

  @override
  ImageStreamCompleter loadImage(
    _SynchronousFailingImage key,
    ImageDecoderCallback decode,
  ) =>
      _FailingImageStreamCompleter();

  @override
  bool operator ==(Object other) =>
      other is _SynchronousFailingImage && other.coordinates == coordinates;

  @override
  int get hashCode => coordinates.hashCode;
}

/// 在 listener 注册的同一调用栈内报告错误（标准 ImageStreamCompleter
/// 对「已有错误后注册 listener」的既有语义），不经过全局错误上报通道。
class _FailingImageStreamCompleter extends ImageStreamCompleter {
  @override
  void addListener(ImageStreamListener listener) {
    // reportErrors: false 表示该错误由 listener 处理，避免报告到测试框架的
    // 全局错误通道；测试仍会检查覆盖层与 markNeedsBuild 异常。
    super.addListener(ImageStreamListener(
      listener.onImage,
      onError: listener.onError,
      onChunk: listener.onChunk,
      reportErrors: false,
    ));
    reportError(
      exception: StateError('tile failed'),
      context: DiagnosticsNode.message('tile load failed'),
      silent: true,
    );
  }
}

class _FailingTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      _SynchronousFailingImage(coordinates);
}

void main() {
  group('MapPage', () {
    // M3（安全批次 2）：地图瓦片改按档位门控——既有用例默认云端档（照旧渲染）。
    setUp(() => SharedPreferences.setMockInitialValues({'active_mode': 'cloud'}));

    testWidgets('M3 本地档：不渲染 TileLayer，显示加载按钮与说明', (tester) async {
      SharedPreferences.setMockInitialValues({'active_mode': 'local'});
      final (tmp, db, container, router) =
          _fixture([_gpsPhoto('g1', 31.2, 121.4)], tileProvider: _MockTileProvider());
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      expect(find.byType(TileLayer), findsNothing);
      expect(find.text('加载地图底图（需联网）'), findsOneWidget);
      expect(find.text('本地模式不自动加载地图底图'), findsOneWidget);
      expect(find.byType(MarkerLayer), findsOneWidget, reason: '照片标记照常');
    });

    testWidgets('M3 本地档：点「加载地图底图（需联网）」后本次页面渲染 TileLayer',
        (tester) async {
      SharedPreferences.setMockInitialValues({'active_mode': 'local'});
      final (tmp, db, container, router) =
          _fixture([_gpsPhoto('g1', 31.2, 121.4)], tileProvider: _MockTileProvider());
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();
      expect(find.byType(TileLayer), findsNothing);

      await tester.tap(find.text('加载地图底图（需联网）'));
      await tester.pumpAndSettle();

      expect(find.byType(TileLayer), findsOneWidget);
      expect(find.text('加载地图底图（需联网）'), findsNothing);
    });

    testWidgets('M3 云端档：照旧直接渲染瓦片、无加载按钮', (tester) async {
      final (tmp, db, container, router) =
          _fixture([_gpsPhoto('g1', 31.2, 121.4)], tileProvider: _MockTileProvider());
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      expect(find.byType(TileLayer), findsOneWidget);
      expect(find.text('加载地图底图（需联网）'), findsNothing);
    });
    testWidgets('空态：无 GPS 照片显示居中提示文案', (tester) async {
      final tmp = Directory.systemTemp.createTempSync('map_page_empty_test');
      final db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));

      // 插入 2 张无 GPS 的照片
      db.photoMeta.upsert(PhotoMeta(
        id: 'p1',
        path: '/tmp/p1.jpg',
        sha256: 's-p1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 25),
      ));
      db.photoMeta.upsert(PhotoMeta(
        id: 'p2',
        path: '/tmp/p2.jpg',
        sha256: 's-p2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 10, 24),
      ));

      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
        ],
      );

      await _pumpMap(tester, container);
      await tester.pumpAndSettle();

      // 断言空态文案
      expect(find.text('暂无带位置信息的照片'), findsOneWidget);
      // 态 3 追加的 GPS 来源解释
      expect(
        find.text('照片的位置信息来自拍摄时的 GPS 信号，部分相机或截图不含位置'),
        findsOneWidget,
      );
      // 断言 AppBar 标题 / 无地图
      expect(find.text('地图'), findsOneWidget);
      expect(find.byType(FlutterMap), findsNothing);

      db.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets('非空态：有 GPS 照片渲染 FlutterMap + 标记', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9042, 116.4074),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      // 断言 AppBar 标题显示照片计数
      expect(find.text('地图（2 张）'), findsOneWidget);
      // 断言 FlutterMap 渲染
      expect(find.byType(FlutterMap), findsOneWidget);
      // 断言 MarkerLayer 渲染（通过找 GestureDetector，每个 marker 包一个）
      // 注意：flutter_map 内部也会用 GestureDetector，所以用 findsWidgets
      expect(find.byType(GestureDetector), findsWidgets);
      // 态 1：瓦片正常时不弹失败覆盖层
      expect(find.text('无网络，暂不显示地图底色'), findsNothing);
    });

    testWidgets('态 1：3 张 GPS 照片的标记坐标经 GCJ02 转换且瓦片源为高德', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9062, 116.3912),
          _gpsPhoto('p2', 31.2304, 121.4737),
          _gpsPhoto('p3', 40.7128, -74.006),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final layer = tester.widget<MarkerLayer>(find.byType(MarkerLayer));
      expect(layer.markers, hasLength(3));
      expect(layer.markers[0].point.longitude,
          isNot(closeTo(116.3912, 0.000001)));
      expect(layer.markers[0].point.latitude,
          isNot(closeTo(39.9062, 0.000001)));
      expect(layer.markers[1].point.longitude,
          isNot(closeTo(121.4737, 0.000001)));
      // 中国境外照片保持 WGS-84 原坐标
      expect(layer.markers[2].point.longitude, -74.006);
      expect(layer.markers[2].point.latitude, 40.7128);

      final tileLayer = tester.widget<TileLayer>(find.byType(TileLayer));
      expect(tileLayer.urlTemplate, kAmapTileUrlTemplate);
      expect(tileLayer.urlTemplate, contains('autonavi.com'));
      expect(tileLayer.subdomains, kAmapSubdomains);
      expect(tileLayer.tileProvider.headers['User-Agent'],
          'flutter_map ($kUserAgentPackageName)');
      expect(tileLayer.errorImage, isNotNull);
      expect(tileLayer.errorTileCallback, isNotNull);
    });

    testWidgets('态 2：7 次瓦片失败不弹覆盖层', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9062, 116.3912),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));
      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final (callback, dispose) = _tileCallback(tester);
      addTearDown(dispose);
      for (var i = 0; i < kTileFailureOverlayThreshold - 1; i++) {
        callback();
        await tester.pump();
      }

      // Check that the overlay text is NOT present
      expect(find.text('无网络，暂不显示地图底色'), findsNothing);
      // Check that the overlay ColoredBox is NOT present
      expect(find.byWidgetPredicate((widget) =>
        widget is ColoredBox && widget.color == const Color(0xCCFFFFFF)
      ), findsNothing);
    });

    testWidgets('态 2：达到阈值且零成功弹出覆盖层，标记仍可见', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9062, 116.3912),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));
      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final (callback, dispose) = _tileCallback(tester);
      addTearDown(dispose);
      for (var i = 0; i < kTileFailureOverlayThreshold; i++) {
        callback();
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(find.text('无网络，暂不显示地图底色'), findsOneWidget);
      expect(find.byType(IgnorePointer), findsWidgets);
      expect(find.byType(MarkerLayer), findsOneWidget);
      expect(
        tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers,
        hasLength(2),
      );
    });

    testWidgets('态 2：未达阈值且已有成功瓦片时不弹覆盖层', (tester) async {
      // 失败瓦片用手动触发回调的纯模拟场景；成功清零语义由
      // tileFailureOverlayVisible 纯函数门控测试锁定。
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9062, 116.3912),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));
      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final (callback, dispose) = _tileCallback(tester);
      addTearDown(dispose);
      for (var i = 0; i < kTileFailureOverlayThreshold - 1; i++) {
        callback();
        await tester.pump();
      }
      expect(find.text('无网络，暂不显示地图底色'), findsNothing);
      expect(find.byType(MarkerLayer), findsOneWidget);
    });

    testWidgets('态 2：build 阶段瓦片失败不抛异常，覆盖层仍会出现', (tester) async {
      // 真实路径：flutter_map 在 didChangeDependencies 里开始加载瓦片，
      // ImageProvider.resolve 的错误可能在 build 作用域尚未关闭时回调，
      // 此时 setState 会触发「markNeedsBuild() called during build」。
      final (tmp, db, container, router) = _fixture(
        [_gpsPhoto('p1', 39.9062, 116.3912)],
        tileProvider: _FailingTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(MarkerLayer), findsOneWidget);
      expect(find.text('无网络，暂不显示地图底色'), findsOneWidget);
    });

    testWidgets('坐标转换锁：中国境内偏移，境外原样', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9042, 116.4074),
          _gpsPhoto('p2', 40.7128, -74.006),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final markers =
          tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers;
      expect(markers[0].point.longitude, greaterThan(116.4074));
      expect(markers[0].point.latitude, isNot(39.9042));
      expect(markers[1].point, const LatLng(40.7128, -74.006));
    });

    testWidgets('视野自动适配：CameraFit 覆盖全部标记点位（padding 48/maxZoom 14/minZoom 3）',
        (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9042, 116.4074),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final options =
          tester.widget<FlutterMap>(find.byType(FlutterMap)).options;
      final fit = options.initialCameraFit! as FitCoordinates;
      // 视野适配与标记共用同一份 GCJ02 点位列表。
      final expectedPoints =
          tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers
              .map((m) => m.point)
              .toList();
      expect(fit.coordinates, expectedPoints);
      expect(fit.padding, const EdgeInsets.all(48));
      expect(fit.maxZoom, 14);
      expect(fit.minZoom, 3);

      // 实际相机：适配已生效且缩放被钳在 [3, 14] 区间内。
      final camera = MapCamera.of(tester.element(find.byType(MarkerLayer)));
      expect(camera.zoom, inInclusiveRange(3, 14));
    });

    testWidgets('单张 GPS 照片：视野适配钳到 maxZoom 14', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [_gpsPhoto('p1', 39.9042, 116.4074)],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final camera = MapCamera.of(tester.element(find.byType(MarkerLayer)));
      expect(camera.zoom, closeTo(14, 0.01));
      // 相机中心即该照片（GCJ02 后）的点位。
      final expected = tester
          .widget<MarkerLayer>(find.byType(MarkerLayer))
          .markers
          .single
          .point;
      expect(camera.center.latitude, closeTo(expected.latitude, 1e-6));
      expect(camera.center.longitude, closeTo(expected.longitude, 1e-6));
    });

    testWidgets('交互配置：旋转手势禁用，其余交互保留', (tester) async {
      final (tmp, db, container, router) = _fixture(
        [
          _gpsPhoto('p1', 39.9042, 116.4074),
          _gpsPhoto('p2', 31.2304, 121.4737),
        ],
        tileProvider: _MockTileProvider(),
      );
      addTearDown(() => _closeFixture(tmp, db, router));

      await _pumpMap(tester, container, router: router);
      await tester.pumpAndSettle();

      final flags =
          tester.widget<FlutterMap>(find.byType(FlutterMap)).options
              .interactionOptions.flags;
      expect(flags & InteractiveFlag.rotate, 0);
      expect(flags & InteractiveFlag.drag, isNot(0));
      expect(flags & InteractiveFlag.pinchZoom, isNot(0));
      expect(flags & InteractiveFlag.doubleTapZoom, isNot(0));
    });
  });
}

typedef _Fixture = (
  Directory,
  AppDatabase,
  ProviderContainer,
  GoRouter,
);

typedef _TileCallback = (void Function(), void Function());

PhotoMeta _gpsPhoto(String id, double lat, double lng) => PhotoMeta(
      id: id,
      path: '/tmp/$id.jpg',
      sha256: 's-$id',
      modality: MediaModality.photo,
      timeSource: TimeSource.exif,
      exifTime: DateTime(2026, 10, 25),
      gpsLat: lat,
      gpsLng: lng,
    );

_Fixture _fixture(List<PhotoMeta> photos, {TileProvider? tileProvider}) {
  final tmp = Directory.systemTemp.createTempSync('map_page_gps_test');
  final db = AppDatabase.openAt(
      File('${tmp.path}${Platform.pathSeparator}album.db'));
  for (final photo in photos) {
    db.photoMeta.upsert(photo);
  }
  final container = ProviderContainer(
    overrides: [appDatabaseProvider.overrideWith((ref) => db)],
  );
  final router = GoRouter(
    routes: [
      GoRoute(path: '/', builder: (_, _) => MapPage(tileProvider: tileProvider)),
      GoRoute(
        path: '/photo/:id',
        builder: (_, _) => const Scaffold(body: Text('Photo Detail')),
      ),
    ],
  );
  return (tmp, db, container, router);
}

void _closeFixture(Directory tmp, AppDatabase db, GoRouter router) {
  db.close();
  tmp.deleteSync(recursive: true);
  router.dispose();
}

Future<void> _pumpMap(
  WidgetTester tester,
  ProviderContainer container, {
  GoRouter? router,
  TileProvider? tileProvider,
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: router == null
          ? MaterialApp(home: MapPage(tileProvider: tileProvider))
          : MaterialApp.router(routerConfig: router),
    ),
  );
}

/// 通过真实 [TileImage] 的 `onLoadError` 链路触发页面回调。
/// 在地图首次 pumpAndSettle 完成、TileLayer 确定存在时只捕获一次回调；
/// 之后每次 fire 用这个捕获值，不再在树里重新查找（避免覆盖层重建后
/// `evaluate().single` 抛 Bad state: No element）。
_TileCallback _tileCallback(WidgetTester tester) {
  final layerFinder = find.byType(TileLayer);
  expect(layerFinder, findsOneWidget,
      reason: '捕获失败回调时地图层必须恰好有一个');
  final onError = tester.widget<TileLayer>(layerFinder).errorTileCallback!;

  final cancelLoading = Completer<void>();
  final tile = TileImage(
    vsync: const TestVSync(),
    coordinates: const TileCoordinates(0, 0, 1),
    imageProvider: MemoryImage(kTransparentTileImageBytes),
    onLoadComplete: (_) {},
    onLoadError: (tile, error, stackTrace) {},
    tileDisplay: const TileDisplay.instantaneous(),
    errorImage: MemoryImage(kTransparentTileImageBytes),
    cancelLoading: cancelLoading,
  );
  void fire() => onError(tile, StateError('tile failed'), StackTrace.current);

  void dispose() {
    if (!cancelLoading.isCompleted) cancelLoading.complete();
    // flutter_map 内部负责 TileImage.dispose，重复调用会重复完成 Completer。
  }

  return (fire, dispose);
}

/// 1×1 透明 PNG（与 flutter_map 的 TileProvider.transparentImage 同款），
/// 让手动构造的 TileImage 有合法 ImageProvider 且零网络请求。
final Uint8List kTransparentTileImageBytes = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);
