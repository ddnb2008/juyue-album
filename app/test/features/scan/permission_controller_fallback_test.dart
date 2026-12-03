import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('resolvePhotoPermissionStatus', () {
    test('API<33: photos denied + storage granted => granted (emulator case)', () {
      expect(
        resolvePhotoPermissionStatus(
            PermissionStatus.denied, PermissionStatus.granted),
        PermissionState.granted,
      );
    });

    test('API<33 all denied => denied', () {
      expect(
        resolvePhotoPermissionStatus(
            PermissionStatus.denied, PermissionStatus.denied),
        PermissionState.denied,
      );
    });

    test('API 33+: photos granted => granted, storage ignored', () {
      expect(
        resolvePhotoPermissionStatus(
            PermissionStatus.granted, PermissionStatus.denied),
        PermissionState.granted,
      );
    });

    test('photos limited => granted', () {
      expect(
        resolvePhotoPermissionStatus(
            PermissionStatus.limited, PermissionStatus.denied),
        PermissionState.granted,
      );
    });

    test('photos permanentlyDenied wins over storage granted (no second ask)',
        () {
      expect(
        resolvePhotoPermissionStatus(
            PermissionStatus.permanentlyDenied, PermissionStatus.granted),
        PermissionState.permanentlyDenied,
      );
    });

    test('both permanentlyDenied => permanentlyDenied', () {
      expect(
        resolvePhotoPermissionStatus(PermissionStatus.permanentlyDenied,
            PermissionStatus.permanentlyDenied),
        PermissionState.permanentlyDenied,
      );
    });
  });

  group('PermissionController.refresh', () {
    test('外部可调：平台实时权限变化后 refresh() 把新状态写进 provider', () async {
      var statusValue = 0; // denied
      const ch = MethodChannel('flutter.baseflow.com/permissions/methods');
      TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (call) async =>
              call.method == 'checkPermissionStatus' ? statusValue : null);
      addTearDown(() => TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, null));

      final c = ProviderContainer();
      addTearDown(c.dispose);

      // build() 同步返 denied，内部 refresh() 异步完成（此刻平台=denied）。
      expect(c.read(permissionControllerProvider), PermissionState.denied);
      await Future<void>.delayed(Duration.zero);

      // 用户在系统设置授权 → 外部调 refresh()（生命周期 resumed 通道）→ 状态跟上。
      statusValue = 1; // granted
      await c.read(permissionControllerProvider.notifier).refresh();
      expect(c.read(permissionControllerProvider), PermissionState.granted);

      // 用户在系统设置收回授权 → refresh() 回落 denied。
      statusValue = 0;
      await c.read(permissionControllerProvider.notifier).refresh();
      expect(c.read(permissionControllerProvider), PermissionState.denied);
    });
  });
}
