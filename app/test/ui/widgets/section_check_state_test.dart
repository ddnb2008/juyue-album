import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/widgets/section_check_state.dart';

void main() {
  group('sectionCheckState', () {
    test('returns none when no ids are selected', () {
      final sectionIds = ['id1', 'id2', 'id3'];
      final selected = <String>{};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.none);
    });

    test('returns all when all ids are selected', () {
      final sectionIds = ['id1', 'id2', 'id3'];
      final selected = {'id1', 'id2', 'id3'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.all);
    });

    test('returns some when only some ids are selected', () {
      final sectionIds = ['id1', 'id2', 'id3'];
      final selected = {'id1', 'id3'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.some);
    });

    test('returns none when section is empty', () {
      final sectionIds = <String>[];
      final selected = {'id1', 'id2'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.none);
    });

    test('returns none when selected ids are not in section', () {
      final sectionIds = ['id1', 'id2', 'id3'];
      final selected = {'id4', 'id5'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.none);
    });

    test('returns some when one id is selected', () {
      final sectionIds = ['id1', 'id2', 'id3'];
      final selected = {'id2'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.some);
    });

    test('returns all when single id section is selected', () {
      final sectionIds = ['id1'];
      final selected = {'id1'};

      final result = sectionCheckState(sectionIds, selected);

      expect(result, SectionCheckState.all);
    });
  });

  group('sectionCheckIconColor（B1 批：none 态对比度收敛）', () {
    final scheme = const ColorScheme.light().copyWith(
      primary: const Color(0xFF123456),
      onSurfaceVariant: const Color(0xFF654321),
    );

    test('none 态=onSurfaceVariant（明色主题下可见，不再是白70）', () {
      final (:icon, :color) = sectionCheckIconColor(SectionCheckState.none, scheme);
      expect(color, scheme.onSurfaceVariant);
      expect(color, isNot(Colors.white70));
      expect(icon, Icons.check_circle_outline);
    });

    test('some/all 态仍为 primary（收敛不连带改他态）', () {
      final some = sectionCheckIconColor(SectionCheckState.some, scheme);
      expect(some.color, scheme.primary);
      expect(some.icon, Icons.indeterminate_check_box);
      final all = sectionCheckIconColor(SectionCheckState.all, scheme);
      expect(all.color, scheme.primary);
      expect(all.icon, Icons.check_circle);
    });
  });
}
