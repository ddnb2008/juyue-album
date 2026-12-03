import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

/// 相册权限三态（Android 13+ READ_MEDIA_IMAGES 为主，
/// limited = 部分授权，对本应用等同 granted）。
enum PermissionState { granted, denied, permanentlyDenied }

PermissionState _mapPhotoStatus(PermissionStatus status) => switch (status) {
      PermissionStatus.granted || PermissionStatus.limited =>
        PermissionState.granted,
      PermissionStatus.permanentlyDenied => PermissionState.permanentlyDenied,
      _ => PermissionState.denied,
    };

/// 双通道裁决：photos 为主（API 33+ = READ_MEDIA_IMAGES）；photos 被判 denied 时
/// 以 storage（API<33 = READ_EXTERNAL_STORAGE）兜底——permission_handler 在
/// API<33 对 photos 组恒报 denied 且不回落 storage（getManifestNames 空列表），
/// 缺此兜底则 Android 11/12 上权限门永远打不开（pm grant 已授予也无效）。
/// API 33+ 上 READ_EXTERNAL_STORAGE 被 manifest maxSdkVersion=32 剪除恒 denied，
/// 真机（READ_MEDIA_IMAGES 已授）走 photos 分支，行为零变化。
/// permanentlyDenied 优先于兜底：photos 明确永久拒绝时不再二次请求。
PermissionState resolvePhotoPermissionStatus(
  PermissionStatus photos,
  PermissionStatus storage,
) {
  final fromPhotos = _mapPhotoStatus(photos);
  return fromPhotos == PermissionState.denied &&
          _mapPhotoStatus(storage) == PermissionState.granted
      ? PermissionState.granted
      : fromPhotos;
}

/// 权限状态 Provider：相册页消费。
///
/// S0 仅做状态机；S1 摄入管线启动前会再次校验。
class PermissionController extends Notifier<PermissionState> {
  @override
  PermissionState build() {
    refresh();
    return PermissionState.denied;
  }

  /// 重新查询平台实时权限并写入状态；公开给生命周期回调——
  /// 用户在系统设置收回/首次授权后回前台时调用（provider 缓存是陈旧值）。
  Future<void> refresh() async {
    try {
      final photos = await Permission.photos.status;
      if (photos == PermissionStatus.granted || photos == PermissionStatus.limited) {
        state = _mapPhotoStatus(photos);
        return;
      }
      // API<33 兜底通道（见 resolvePhotoPermissionStatus 注释）。
      state = resolvePhotoPermissionStatus(photos, await Permission.storage.status);
    } catch (_) {
      // 测试环境 / 部分 ROM 权限服务异常时回落 denied，不阻塞 UI。
      state = PermissionState.denied;
    }
  }

  Future<void> request() async {
    try {
      // ACCESS_MEDIA_LOCATION 与 READ_MEDIA_IMAGES 同组申请：无它时
      // MediaProvider 会抹除返回字节中的 GPS IFD（sha256 与原文件不一致，
      // P0 manifest 对账与 S2 向量锚定失效；详见开发规划 S1 补充记录）。
      await Permission.accessMediaLocation.request();
      var status = await Permission.photos.request();
      if (status == PermissionStatus.denied) {
        // API<33 兜底请求通道（photos 组在旧系统映射为空，请求空转）。
        final storage = await Permission.storage.request();
        if (storage == PermissionStatus.granted ||
            storage == PermissionStatus.limited) {
          status = storage;
        }
      }
      state = _mapPhotoStatus(status);
    } catch (_) {
      state = PermissionState.denied;
    }
  }
}

final permissionControllerProvider =
    NotifierProvider<PermissionController, PermissionState>(
  PermissionController.new,
);
