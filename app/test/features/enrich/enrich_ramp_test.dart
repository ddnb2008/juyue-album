import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';

void main() {
  group('A3 ramp constants', () {
    test('enrichConcurrency target is 48', () {
      // Lock the value so accidental changes are caught.
      expect(AppConfig.enrichConcurrency, equals(48));
    });

    test('ramp start is 8', () {
      expect(AppConfig.enrichRampStart, equals(8));
    });

    test('ramp step is 8', () {
      expect(AppConfig.enrichRampStep, equals(8));
    });

    test('ramp interval is 15s', () {
      expect(AppConfig.enrichRampIntervalSec, equals(15));
    });
  });
}