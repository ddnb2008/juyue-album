import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

void main() {
  test('RequestType.common exists and supports both images and videos', () {
    // Verify photo_manager supports both image and video assets
    expect(RequestType.common, isNotNull);
    expect(RequestType.common.containsImage(), isTrue);
    expect(RequestType.common.containsVideo(), isTrue);
    // common = image + video (no audio)
    expect(RequestType.common.containsAudio(), isFalse);
  });
}