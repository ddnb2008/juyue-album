import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/search/retrieval_v21_logic.dart';

void main() {
  group('seatPlan', () {
    test('auto 等价旧 splitSeats(p)', () {
      expect(seatPlan(0.85, null), splitSeats(0.85));
      expect(seatPlan(0.5, 'auto'), splitSeats(0.5));
      expect(seatPlan(0.0, null), splitSeats(0.0));
    });

    test('text → (20,4)', () {
      expect(seatPlan(0.5, 'text'), (textSeats: 20, visSeats: 4));
    });

    test('visual → (4,20)', () {
      expect(seatPlan(0.5, 'visual'), (textSeats: 4, visSeats: 20));
    });

    test('balanced → (12,12)', () {
      expect(seatPlan(0.5, 'balanced'), (textSeats: 12, visSeats: 12));
    });

    test('非法值 → auto（splitSeats fallback）', () {
      expect(seatPlan(0.85, 'garbage'), splitSeats(0.85));
      expect(seatPlan(0.5, ''), splitSeats(0.5));
    });
  });
}
