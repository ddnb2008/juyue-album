import 'dart:io';

import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import 'local_enrich_fixture.dart';

void main() {
  group('LocalEnrichRunner', () {
    late LocalEnrichFixture fx;
    late PhotoTagDao photoTagDao;
    late VecStore visualVecStore;
    late FakeEggVisionEmbed fakeEmbed;
    late LocalEnrichRunner runner;

    setUp(() {
      fx = localEnrichFixture();
      photoTagDao = fx.photoTagDao;
      visualVecStore = fx.visualVecStore;
      fakeEmbed = fx.embed;
      runner = LocalEnrichRunner(
        embedder: fakeEmbed,
        photoTagDao: photoTagDao,
        visualVecStore: visualVecStore,
      );
    });

    test('enrichOne: embed success → photo_tag + visual_vec written', () async {
      final photoId = 'test_photo_001';
      final imagePath = '/fake/path/image.jpg';

      final result = await runner.enrichOne(
        photoId: photoId,
        imagePath: imagePath,
      );

      // Result shape
      expect(result.partial, isEmpty);
      expect(result.visualVec, isNotNull);
      expect(result.visualVec!.length, 768);
      expect(result.mainTag, isNotNull);
      expect(result.mainTag, inInclusiveRange(0, 7));
      expect(result.rawTags, isNotEmpty);
      expect(result.rawTags.length, lessThanOrEqualTo(15));

      // Each tag is [tag, score] pair
      for (final t in result.rawTags) {
        expect(t.length, 2);
        expect(t[0], isA<String>());
        expect(t[1], isA<num>());
      }

      // DB writes
      final tagRow = photoTagDao.get(photoId);
      expect(tagRow, isNotNull);
      expect(tagRow!.mainTag, result.mainTag);
      expect(tagRow.rawTags.length, result.rawTags.length);

      final vec = visualVecStore.get(photoId);
      expect(vec, isNotNull);
      expect(vec!.length, 768);
    });

    test('enrichOne: embed failure → partial=[vis:embed], no DB writes',
        () async {
      final photoId = 'test_photo_002';
      final imagePath = '/fake/path/image.jpg';

      fakeEmbed.shouldFail = true;

      final result = await runner.enrichOne(
        photoId: photoId,
        imagePath: imagePath,
      );

      // Partial failure
      expect(result.partial, contains('vis:embed'));
      expect(result.visualVec, isNull);
      expect(result.mainTag, isNull);
      expect(result.rawTags, isEmpty);

      // No DB writes
      final tagRow = photoTagDao.get(photoId);
      expect(tagRow, isNull);

      final vec = visualVecStore.get(photoId);
      expect(vec, isNull);
    });

    test('rawTags tags come from vocab', () async {
      final result = await runner.enrichOne(
        photoId: 'test_photo_003',
        imagePath: '/fake/path/image.jpg',
      );

      for (final t in result.rawTags) {
        expect(fakeVocab, contains(t[0]));
      }
    });

    test('mainTag is 0-7', () async {
      final result = await runner.enrichOne(
        photoId: 'test_photo_004',
        imagePath: '/fake/path/image.jpg',
      );

      expect(result.mainTag, inInclusiveRange(0, 7));
    });

    test('m17 anchors：同尺寸坏件被清单 sha 拦下（中文提示重下）', () async {
      final dir = Directory.systemTemp.createTempSync('anchors_bad');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/egg_anchors.bin')
        ..writeAsBytesSync(List<int>.filled(24576, 0));
      await expectLater(
          LocalEnrichRunner.verifyAnchorsIntegrity(f),
          throwsA(isA<StateError>().having((e) => e.message, 'msg',
              contains('模型文件校验失败：egg_anchors.bin'))));
    });
  });
}
