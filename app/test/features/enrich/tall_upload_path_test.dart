// 长图上传路径集成测试（2026-11-16 S3）：验证 _uploadBytesFor 真路径
// 经 debugCompressWithFile 缝捕获参数，验证 tall decision 接线正确
//
// 测试通道说明：photo 分支在测试环境走 AssetEntity 不可达，video 分支=
// thumbPath 文件直传通道，_uploadBytesFor 同一入口（勿让后人误读为「只测视频」）
import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:flutter_image_compress/flutter_image_compress.dart'
    show CompressFormat;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('_uploadBytesFor 长图路径集成', () {
    late Directory tmp;
    late AppDatabase db;
    late ProviderContainer container;

    setUp(() {
      SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
      tmp = Directory.systemTemp.createTempSync('tall_upload_path_');
      db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    });

    tearDown(() {
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('tall 小 JPEG 原图直传：aspect>2 + JPEG + ≤6MiB → 不转码', () async {
      // 1000×3000 = 3M 像素，aspect = 3.0 > 2.0
      // 文件 ~6字节 < 6MiB，应走 original 直传
      final jpegBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
      final file = File('${tmp.path}/tall_small.jpg')..writeAsBytesSync(jpegBytes);
      
      db.photoMeta.upsert(PhotoMeta(
        id: 't1',
        path: 'unused', // video 分支不用 path
        sha256: 't1',
        modality: MediaModality.photo,
        kind: 'video', // video 分支走 thumbPath 直传
        thumbPath: file.path,
        width: 1000,
        height: 3000,
      ));

      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      
      var compressCalled = false;
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async {
        compressCalled = true;
        return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      };
      
      final client = _CapturingClient();
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      
      await c.start();
      
      // 验证：debugCompressWithFile 未被调用（原图直传）
      expect(compressCalled, isFalse, reason: '小 tall JPEG 应直传不转码');
      // 验证：上传字节 = 原文件字节
      expect(client.uploadBytes, jpegBytes);
      // 验证：宽高 = 原图宽高
      expect(client.width, 1000);
      expect(client.height, 3000);
    });

    test('tall PNG 强制转码：aspect>2 + 非 JPEG → debugCompressWithFile 被调用', () async {
      // 1000×3000 = 3M 像素，aspect = 3.0 > 2.0
      // PNG 头，应走 transcode 路径
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]);
      final file = File('${tmp.path}/tall.png')..writeAsBytesSync(pngBytes);
      
      db.photoMeta.upsert(PhotoMeta(
        id: 't2',
        path: 'unused',
        sha256: 't2',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: file.path,
        width: 1000,
        height: 3000,
      ));

      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      
      int? capturedLongEdge;
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async {
        // minWidth/minHeight 对应 longEdge 口径（无旋转时 minWidth=outWidth）
        capturedLongEdge = minWidth > minHeight ? minWidth : minHeight;
        return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      };
      
      final client = _CapturingClient();
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      
      await c.start();
      
      // 验证：debugCompressWithFile 被调用（强制转码）
      expect(capturedLongEdge, isNotNull, reason: 'tall PNG 应走转码路径');
      // 验证：longEdge = targetLong = min(3000, 18M ~/ 1000) = min(3000, 18000) = 3000
      expect(capturedLongEdge, 3000, reason: 'targetLong 应为 3000');
    });

    test('非 tall JPEG 1920×1080 → longEdge = 1280（回归锚）', () async {
      // 1920×1080，aspect = 1.78 < 2.0，走旧 1280 转码路径
      final jpegBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
      final file = File('${tmp.path}/normal.jpg')..writeAsBytesSync(jpegBytes);
      
      db.photoMeta.upsert(PhotoMeta(
        id: 't3',
        path: 'unused',
        sha256: 't3',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: file.path,
        width: 1920,
        height: 1080,
      ));

      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      
      int? capturedLongEdge;
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async {
        capturedLongEdge = minWidth > minHeight ? minWidth : minHeight;
        return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      };
      
      final client = _CapturingClient();
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      
      await c.start();
      
      // 验证：longEdge = 1280（旧路径回归锚）
      expect(capturedLongEdge, 1280, reason: '非 tall 图应走 1280 转码');
    });

    test('tall JPEG 6-8MiB 死区修复：强制转码而非原图直传', () async {
      // 1000×3000 = 3M 像素，aspect = 3.0 > 2.0
      // 文件 7MiB（在 6-8MiB 死区），应强制转码（修复后）
      final jpegBytes = Uint8List(7 * 1024 * 1024);
      jpegBytes[0] = 0xFF;
      jpegBytes[1] = 0xD8;
      jpegBytes[2] = 0xFF;
      jpegBytes[3] = 0xE0;
      final file = File('${tmp.path}/tall_7mb.jpg')..writeAsBytesSync(jpegBytes);
      
      db.photoMeta.upsert(PhotoMeta(
        id: 't4',
        path: 'unused',
        sha256: 't4',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: file.path,
        width: 1000,
        height: 3000,
      ));

      container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWith((ref) async => db),
      ]);
      final c = container.read(enrichControllerProvider.notifier);
      
      var compressCalled = false;
      int? capturedLongEdge;
      c.debugCompressWithFile = (
        String path, {
        required int minWidth,
        required int minHeight,
        required int inSampleSize,
        required int quality,
        required int rotate,
        required bool autoCorrectionAngle,
        required CompressFormat format,
      }) async {
        compressCalled = true;
        capturedLongEdge = minWidth > minHeight ? minWidth : minHeight;
        // 返回小字节模拟压缩结果
        return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      };
      
      final client = _CapturingClient();
      c.debugClient = client;
      c.debugRamp = (
        target: 1,
        start: 1,
        step: 1,
        interval: Duration.zero,
      );
      
      await c.start();
      
      // 验证：debugCompressWithFile 被调用（死区修复锁）
      expect(compressCalled, isTrue, reason: '6-8MiB tall JPEG 应强制转码');
      // 验证：longEdge = targetLong = min(3000, 18M ~/ 1000) = 3000
      expect(capturedLongEdge, 3000, reason: 'targetLong 应为 3000');
      // 验证：上传字节 = mock 返回的小字节（非原 7MiB）
      expect(client.uploadBytes!.length, lessThan(100));
      // 验证：宽高 = compressParams 输出（1000×3000 @ longEdge 3000 = 1000×3000）
      expect(client.width, 1000);
      expect(client.height, 3000);
    });
  });
}

class _CapturingClient extends EnrichClient {
  _CapturingClient()
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  Uint8List? uploadBytes;
  int? width;
  int? height;

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    this.uploadBytes = uploadBytes;
    this.width = width;
    this.height = height;
    return EnrichResult(
      tags: const [
        ['示例', 0.9]
      ],
      top: '示例',
      mainTag: 0,
      ocrText: '',
      nBlocks: 0,
      meanScore: 0,
      density: 0,
      ocrVec: null,
      visualVec: Float32List(1152),
      partial: const [],
      faces: const [],
    );
  }
}
