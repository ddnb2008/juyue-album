import 'dart:typed_data';

import 'package:juyue_album/features/local_mode/vocab_readout.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VocabReadout.readout', () {
    test('fake vocab 4 words + fake matrix 4×3 → 4 sorted results', () {
      // vec = [1, 2, 3]
      // matrix (4×3):
      //   row 0: [1, 0, 0]
      //   row 1: [0, 1, 0]
      //   row 2: [0, 0, 1]
      //   row 3: [1, 1, 1]
      // cos(vec, row0) = 1/sqrt(14) ≈ 0.267
      // cos(vec, row1) = 2/sqrt(14) ≈ 0.535
      // cos(vec, row2) = 3/sqrt(14) ≈ 0.802
      // cos(vec, row3) = 6/(sqrt(14)*sqrt(3)) ≈ 0.926
      final vec = Float32List.fromList([1.0, 2.0, 3.0]);
      final vocab = ['a', 'b', 'c', 'd'];
      final matrix = Float32List.fromList([
        1.0, 0.0, 0.0, // row 0
        0.0, 1.0, 0.0, // row 1
        0.0, 0.0, 1.0, // row 2
        1.0, 1.0, 1.0, // row 3
      ]);

      final result = VocabReadout.readout(
        vec,
        vocab: vocab,
        vocabMatrix: matrix,
        vocabDim: 3,
      );

      expect(result.length, 4);
      // descending order
      expect(result[0].tag, 'd');
      expect(result[1].tag, 'c');
      expect(result[2].tag, 'b');
      expect(result[3].tag, 'a');
      // cos values
      expect(result[0].cos, closeTo(0.926, 0.001));
      expect(result[1].cos, closeTo(0.802, 0.001));
      expect(result[2].cos, closeTo(0.535, 0.001));
      expect(result[3].cos, closeTo(0.267, 0.001));
    });

    test('tie → lower vocab index first', () {
      // vec = [1, 1, 0]
      // matrix (3×3):
      //   row 0: [1, 0, 0] → cos = 1/sqrt(2) ≈ 0.707
      //   row 1: [1, 0, 0] → cos = 1/sqrt(2) ≈ 0.707 (tie with row 0)
      //   row 2: [0, 1, 0] → cos = 1/sqrt(2) ≈ 0.707 (tie with row 0, 1)
      final vec = Float32List.fromList([1.0, 1.0, 0.0]);
      final vocab = ['x', 'y', 'z'];
      final matrix = Float32List.fromList([
        1.0, 0.0, 0.0,
        1.0, 0.0, 0.0,
        0.0, 1.0, 0.0,
      ]);

      final result = VocabReadout.readout(
        vec,
        vocab: vocab,
        vocabMatrix: matrix,
        vocabDim: 3,
      );

      expect(result.length, 3);
      // all tied, so vocab index order
      expect(result[0].tag, 'x');
      expect(result[1].tag, 'y');
      expect(result[2].tag, 'z');
    });

    test('topK=2 → exactly 2', () {
      final vec = Float32List.fromList([1.0, 2.0, 3.0]);
      final vocab = ['a', 'b', 'c', 'd'];
      final matrix = Float32List.fromList([
        1.0, 0.0, 0.0,
        0.0, 1.0, 0.0,
        0.0, 0.0, 1.0,
        1.0, 1.0, 1.0,
      ]);

      final result = VocabReadout.readout(
        vec,
        vocab: vocab,
        vocabMatrix: matrix,
        vocabDim: 3,
        topK: 2,
      );

      expect(result.length, 2);
      expect(result[0].tag, 'd');
      expect(result[1].tag, 'c');
    });

    test('dim mismatch → ArgumentError', () {
      final vec = Float32List.fromList([1.0, 2.0, 3.0]); // 3-dim
      final vocab = ['a', 'b'];
      final matrix = Float32List.fromList([
        1.0, 0.0, 0.0, 0.0, // 4-dim rows
        0.0, 1.0, 0.0, 0.0,
      ]);

      expect(
        () => VocabReadout.readout(
          vec,
          vocab: vocab,
          vocabMatrix: matrix,
          vocabDim: 4, // claims 4-dim but vec is 3-dim
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('empty vocab → empty list', () {
      final vec = Float32List.fromList([1.0, 2.0, 3.0]);
      final vocab = <String>[];
      final matrix = Float32List(0);

      final result = VocabReadout.readout(
        vec,
        vocab: vocab,
        vocabMatrix: matrix,
        vocabDim: 3,
      );

      expect(result, isEmpty);
    });

    test('cos numerics = hand-computed (non-unit inputs)', () {
      // vec = [2, 4] (non-unit)
      // matrix (2×2):
      //   row 0: [3, 0] (non-unit)
      //   row 1: [0, 6] (non-unit)
      // cos(vec, row0) = 6 / (sqrt(20) * 3) = 6 / (3 * sqrt(20)) = 2/sqrt(20) ≈ 0.447
      // cos(vec, row1) = 24 / (sqrt(20) * 6) = 4/sqrt(20) ≈ 0.894
      final vec = Float32List.fromList([2.0, 4.0]);
      final vocab = ['p', 'q'];
      final matrix = Float32List.fromList([
        3.0, 0.0,
        0.0, 6.0,
      ]);

      final result = VocabReadout.readout(
        vec,
        vocab: vocab,
        vocabMatrix: matrix,
        vocabDim: 2,
      );

      expect(result.length, 2);
      expect(result[0].tag, 'q');
      expect(result[0].cos, closeTo(0.894, 0.001));
      expect(result[1].tag, 'p');
      expect(result[1].cos, closeTo(0.447, 0.001));
    });
  });
}
