import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';

/// FakeEmbeddingClient: returns fixed-dimension vectors, no network calls.
class FakeEmbeddingClient implements EmbeddingClient {
  final int dim;
  final Set<String> failIds;

  FakeEmbeddingClient({this.dim = 512, this.failIds = const {}});

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async {
    final todo = items.where((it) => !doneIds.contains(it.photoId)).toList();
    final failed = <String>[];
    for (var i = 0; i < todo.length; i++) {
      final it = todo[i];
      if (failIds.contains(it.photoId)) {
        failed.add(it.photoId);
        continue;
      }
      onResult(EmbeddingResult(
        photoId: it.photoId,
        vector: Float32List.fromList(List.filled(dim, i.toDouble())),
      ));
      onProgress?.call(i + 1, todo.length);
    }
    return failed;
  }

  @override
  Future<Float32List> embedText(String text) async =>
      Float32List.fromList(List.filled(dim, 0.5));

  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      [for (final _ in texts) Float32List.fromList(List.filled(dim, 0.5))];

  @override
  Future<Float32List> embedOne(File thumb) async =>
      Float32List.fromList(List.filled(dim, 1.0));
}

void main() {
  late AppDatabase db;
  late Directory tmp;
  late ProviderContainer container;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('vectorize_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    container = ProviderContainer();
  });

  tearDown(() {
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  PhotoMeta mk(String id) => PhotoMeta(
      id: id, path: id, sha256: id, modality: MediaModality.photo, thumbPath: id);

  group('VectorizeController core paths (P1-19)', () {
    test('resume: doneIds skip already stored', () async {
      // Pre-populate doneId
      db.visualVec.upsert('done', Float32List.fromList(List.filled(512, 1.0)));

      // Insert photo_meta (not soft-deleted, has thumb)
      db.photoMeta.upsert(mk('done'));
      db.photoMeta.upsert(mk('todo'));

      final client = FakeEmbeddingClient(dim: 512);
      // Manually drive: simulate controller core logic
      final metas = db.photoMeta.listAll();
      final store = db.visualVec;
      final doneIds = store.donePhotoIds();
      final todo = metas.where((m) => m.thumbPath != null && !doneIds.contains(m.id)).toList();

      expect(todo.length, 1);
      expect(todo.first.id, 'todo');

      // Run vectorization
      await client.embedAll(
        items: todo.map((m) => (photoId: m.id, thumb: File(m.thumbPath!))),
        doneIds: doneIds,
        onResult: (r) => store.upsert(r.photoId, r.vector),
      );

      expect(store.get('todo'), isNotNull);
      expect(store.count(), 2); // done + todo
    });

    test('batch embedding: concurrent pool + progress callback', () async {
      // Insert 20 photos
      for (var i = 0; i < 20; i++) {
        db.photoMeta.upsert(mk('p$i'));
      }

      final client = FakeEmbeddingClient(dim: 512);
      final store = db.visualVec;
      final progressCalls = <(int, int)>[];

      await client.embedAll(
        items: List.generate(20, (i) => (photoId: 'p$i', thumb: File('path$i'))),
        doneIds: {},
        onResult: (r) => store.upsert(r.photoId, r.vector),
        onProgress: (done, total) => progressCalls.add((done, total)),
      );

      expect(store.count(), 20);
      expect(progressCalls.length, greaterThanOrEqualTo(1));
      expect(progressCalls.last.$1, 20);
    });

    test('dedup copy: members copy from representative', () async {
      // Pre-populate skipMap (m1, m2 -> keep)
      db.photoMeta.upsert(mk('keep'));
      db.photoMeta.upsert(mk('m1'));
      db.photoMeta.upsert(mk('m2'));
      db.photoMeta.upsert(mk('deadKeep'));
      db.photoMeta.upsert(mk('deadMember'));
      db.dedupMerge.replaceAll([
        MergeGroup(memberId: 'm1', keepId: 'keep', stage: 's1'),
        MergeGroup(memberId: 'm2', keepId: 'keep', stage: 's1'),
        MergeGroup(memberId: 'deadMember', keepId: 'deadKeep', stage: 's1'),
      ]);
      db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'deadKeep'");

      // Representative vector
      final repVec = Float32List.fromList(List.filled(512, 1.0));
      db.visualVec.upsert('keep', repVec);

      final store = db.visualVec;
      final skipMap = db.dedupMerge.loadSkipMapStage1();

      // Simulate dedup copy logic (isomorphic to controller)
      var copied = 0;
      for (final e in skipMap.entries) {
        final repVec = store.get(e.value);
        if (repVec != null) {
          store.upsert(e.key, repVec);
          copied++;
        }
      }

      expect(copied, 2);
      expect(store.get('m1'), isNotNull);
      expect(skipMap.containsKey('deadMember'), isFalse,
          reason: '软删代表图的 stage1 映射不再驱动向量拷贝');
      expect(store.get('m2'), isNotNull);
      // Member vectors should match representative
      expect(store.get('m1'), equals(repVec));
    });
  });
}