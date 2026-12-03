import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/search/retrieval_v21_logic.dart';

void main() {
  group('isGarbageOcr', () {
    test('计算器按键乱码 → true', () {
      expect(isGarbageOcr('x\n9\nMIC\n8\n5\nIT\n4\nC\nSAE\nA\nM\n+'), isTrue);
    });
    test('中文 → false', () {
      expect(isGarbageOcr('支支付宝\n推荐使用支付宝'), isFalse);
    });
    test('无中文但长英文词(≥4) → false', () {
      expect(isGarbageOcr('PAINTEDFACE 255 273'), isFalse);
    });
    test('空/null → true', () {
      expect(isGarbageOcr(''), isTrue);
      expect(isGarbageOcr(null), isTrue);
    });
  });
  group('docJunk', () {
    test('document → true', () {
      expect(docJunk(modality: 'document', maxOcrLen: 0), isTrue);
    });
    test('screenshot 长文 → true; 短文 → false', () {
      expect(docJunk(modality: 'screenshot', maxOcrLen: 1024), isTrue);
      expect(docJunk(modality: 'screenshot', maxOcrLen: 14), isFalse);
    });
    test('photo → false', () {
      expect(docJunk(modality: 'photo', maxOcrLen: 999), isFalse);
    });
    test('null modality → false', () {
      expect(docJunk(modality: null, maxOcrLen: 999), isFalse);
    });
  });
  group('extremeAspect', () {
    test('673x15185 → true; 3072x4096 → false', () {
      expect(extremeAspect(673, 15185), isTrue);
      expect(extremeAspect(3072, 4096), isFalse);
    });
    test('null/0 → false', () {
      expect(extremeAspect(null, 100), isFalse);
      expect(extremeAspect(0, 0), isFalse);
    });
  });
  group('splitSeats', () {
    test('p=0.85 → 20/4; p=0 → 4/20; p=1 → 20/4（cap）', () {
      expect(splitSeats(0.85), (textSeats: 20, visSeats: 4));
      expect(splitSeats(0.0), (textSeats: 4, visSeats: 20));
      expect(splitSeats(1.0), (textSeats: 20, visSeats: 4));
    });
  });
}
