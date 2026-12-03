// P5：share_channel —— mock binary messenger 断言参数与返回映射。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/platform/share_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('shareImage 传 path 且成功返回 true', () async {
    String? gotMethod;
    dynamic gotArgs;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), (call) async {
      gotMethod = call.method;
      gotArgs = call.arguments;
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), null));
    final ok = await shareImage('/sdcard/DCIM/a.jpg');
    expect(ok, isTrue);
    expect(gotMethod, 'shareImage');
    expect(gotArgs, '/sdcard/DCIM/a.jpg');
  });

  test('channel 异常 → 返回 false 不抛', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), (call) async {
      throw PlatformException(code: 'ENOENT');
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), null));
    expect(await shareImage('/x'), isFalse);
  });

  test('shareImages 传 path 列表且成功返回 true（B3 U1）', () async {
    String? gotMethod;
    dynamic gotArgs;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), (call) async {
      gotMethod = call.method;
      gotArgs = call.arguments;
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), null));
    final ok = await shareImages(['/a.jpg', '/b.jpg']);
    expect(ok, isTrue);
    expect(gotMethod, 'shareImages');
    expect(gotArgs, ['/a.jpg', '/b.jpg']);
  });

  test('shareImages 异常 → 返回 false 不抛（B3 U1）', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), (call) async {
      throw PlatformException(code: 'ESHARE');
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app/share'), null));
    expect(await shareImages(['/x']), isFalse);
  });
}
