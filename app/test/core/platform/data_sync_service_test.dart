import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/platform/data_sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DataSyncService', () {
    const channel = MethodChannel('app/task');
    final List<MethodCall> log = <MethodCall>[];

    setUp(() {
      log.clear();
      DataSyncService.reset();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
        log.add(methodCall);
        return true;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('start calls startDataSync method', () async {
      await DataSyncService.start();
      expect(log, hasLength(1));
      expect(log[0].method, 'startDataSync');
      expect(DataSyncService.isRunning, isTrue);
    });

    test('start is idempotent (no double-start)', () async {
      await DataSyncService.start();
      await DataSyncService.start();
      expect(log, hasLength(1)); // Only one call
      expect(DataSyncService.isRunning, isTrue);
    });

    test('stop calls stopDataSync method', () async {
      await DataSyncService.start();
      log.clear();
      await DataSyncService.stop();
      expect(log, hasLength(1));
      expect(log[0].method, 'stopDataSync');
      expect(DataSyncService.isRunning, isFalse);
    });

    test('stop is idempotent (no double-stop)', () async {
      await DataSyncService.stop();
      expect(log, isEmpty); // No call when not running
      expect(DataSyncService.isRunning, isFalse);
    });

    test('start handles PlatformException gracefully', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
        throw PlatformException(code: 'ERROR', message: 'Test error');
      });
      await DataSyncService.start(); // Should not throw
      expect(DataSyncService.isRunning, isFalse);
    });

    test('stop handles PlatformException gracefully', () async {
      await DataSyncService.start();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
        throw PlatformException(code: 'ERROR', message: 'Test error');
      });
      await DataSyncService.stop(); // Should not throw
      expect(DataSyncService.isRunning, isTrue); // State unchanged on error
    });

    test('start handles MissingPluginException gracefully', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await DataSyncService.start(); // Should not throw
      expect(DataSyncService.isRunning, isFalse);
    });

    test('stop handles MissingPluginException gracefully', () async {
      await DataSyncService.start();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await DataSyncService.stop(); // Should not throw
      expect(DataSyncService.isRunning, isTrue); // State unchanged on error
    });
  });
}
