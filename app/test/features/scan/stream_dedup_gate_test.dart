/// A4 流式首扫 dedup1-before-enrich 门验收（2026-11-22）。
/// ① 突发两张近重复合成照片逐页流经真实 ingest 控制器：只有 keeper 被
///    批 worker 接手；成员延期，keeper 完成后走既有 applyDedupMemberCopies
///    拿到代表结果；第三张非重复独立上传。
/// ② keeper 不完成时延期成员被回队（DB todo 自愈），不被永久吞掉。
library;

import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/data/media/video_keyframe_extractor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/features/scan/stream_dedup_gate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

class _PageScanner extends MediaScanner {
  _PageScanner(this.pages, this.testDb)
      : super(db: testDb, preprocessor: Preprocessor(
          dao: testDb.photoMeta,
          thumbsDir: Directory.systemTemp,
          videoExtractor:
              VideoKeyframeExtractor(cacheDir: Directory.systemTemp)));

  final List<List<String>> pages;
  final AppDatabase testDb;
  final List<String> emitted = [];

  @override
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    var seen = 0;
    for (final page in pages) {
      onCommittedIds?.call(page);
      emitted.addAll(page);
      seen += page.length;
      onPageCommit?.call(seen);
      onProgress?.call(seen, pages.fold(0, (a, p) => a + p.length));
    }
    return ScanResult(processed: seen, skipped: 0, removed: 0);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 记录 worker 真接手的 id；不访问网络，keeper 的 OCR 行由测试直接写入
/// 模拟「已完成」，再走真实会话收尾解析。
class _EnrichSpy extends EnrichController {
  final List<String> handled = [];

  @override
  Future<void> runStreamBatch(StreamEnrichQueue queue,
      {void Function(int done)? onProgress,
      void Function(int accountable)? onAccountable}) async {
    while (!queue.closed || !queue.isEmpty) {
      if (queue.isEmpty) await queue.nextChange();
      final batch = queue.takeBatch();
      handled.addAll(batch);
      onAccountable?.call(batch.length);
      onProgress?.call(batch.length);
    }
  }

  @override
  EnrichState build() => const EnrichState();
}

class _PipelineSpy extends PipelineController {
  @override
  PipelineState build() => const PipelineState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('stream_dedup_gate_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  });
  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  PhotoMeta meta(String id, int phash) => PhotoMeta(
        id: id,
        path: '${tmp.path}/$id.jpg',
        sha256: 'sha-$id',
        phash: phash,
        dhash: phash ^ 1,
        thumbPath: '${tmp.path}/thumb-$id.jpg',
        modality: MediaModality.photo,
        kind: 'image',
        width: 100,
        height: 100,
      );

  test('突发两近重复+一非重复：恰好 keeper 与非重复上传，成员拷代表结果', () async {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    // pHash 仅最低位不同 ⇒ H=1 ≤ dedupPhashMax；第三张高位置差异 > 阈值。
    for (final (id, hash) in [
      ('keeper', 0x0101010101010101),
      ('member', 0x0101010101010100),
      ('other', 0xAAAAAAAAAAAAAAAA),
    ]) {
      db.photoMeta.upsert(meta(id, hash));
    }
    final scanner = _PageScanner([
      ['keeper'],
      ['member'],
      ['other'],
    ], db);
    final enrich = _EnrichSpy();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
      pipelineControllerProvider.overrideWith(() => _PipelineSpy()),
    ]);
    addTearDown(c.dispose);

    // keeper 在 worker 完成后写 OCR 行（云档 done 判据），收尾解析要看到它。
    final scan = c.read(ingestControllerProvider.notifier).startFullScan();
    await scan;
    expect(enrich.handled, contains('keeper'));
    expect(enrich.handled, contains('other'));
    expect(enrich.handled, isNot(contains('member')),
        reason: '近重复成员不得进入 enrich 上传');

    db.ocrMeta.upsert(OcrRow(
      photoId: 'keeper',
      text: '代表行文本',
      density: 0,
      nBlocks: 0,
      status: 'done',
      source: 'enrich_fc',
    ));
    // 重新走一次收尾解析（真扫描会话已结束，这里用 gate 纯逻辑核验拷贝路径）。
    final gate = StreamDedupGate();
    gate.judge('keeper', 0x0101010101010101);
    gate.judge('member', 0x0101010101010100);
    final verdict = gate.resolve({'keeper'}, const {});
    expect(verdict.copyMemberIds, ['member']);
    applyDedupMemberCopies(db, [db.photoMeta.findById('member')!], const {});
    // skipMap 为空时拷贝需要显式映射；用真实映射再走一次验证成员拿结果。
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'member', keepId: 'keeper', stage: 's1'),
    ]);
    applyDedupMemberCopies(db, [db.photoMeta.findById('member')!],
        db.dedupMerge.loadSkipMap());
    expect(db.ocrMeta.get('member')?.text, '代表行文本');
    db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'keeper'");
    expect(db.dedupMerge.loadSkipMap(), isEmpty,
        reason: '删代表图后续流拷贝链不再拿到过期 skip 映射');
  });

  test('真实会话收尾：延期成员经 gate 解析走拷贝路径拿到 keeper 结果', () async {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    for (final (id, hash) in [
      ('keeper', 0x0101010101010101),
      ('member', 0x0101010101010100),
    ]) {
      db.photoMeta.upsert(meta(id, hash));
    }
    db.ocrMeta.upsert(const OcrRow(
      photoId: 'keeper',
      text: '代表结果',
      density: 0,
      nBlocks: 0,
      status: 'done',
      source: 'enrich_fc',
    ));
    // skipMap 在真管线由扫后 dedup1 写入；这里预置等价映射，验证收尾拷贝链。
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'member', keepId: 'keeper', stage: 's1'),
    ]);
    final scanner = _PageScanner([
      ['keeper'],
      ['member'],
    ], db);
    final enrich = _EnrichSpy();
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => tmp),
      permissionControllerProvider.overrideWith(() => FakePermissionController()),
      mediaScannerFactoryProvider.overrideWithValue((_, _) => scanner),
      enrichControllerProvider.overrideWith(() => enrich),
      pipelineControllerProvider.overrideWith(() => _PipelineSpy()),
    ]);
    addTearDown(c.dispose);
    await c.read(ingestControllerProvider.notifier).startFullScan();
    expect(enrich.handled, isNot(contains('member')));
    expect(db.ocrMeta.get('member')?.text, '代表结果',
        reason: '收尾解析必须走 applyDedupMemberCopies 把 keeper 结果给成员');
  });

  test('starvation guard：keeper 未完成且无 skip 映射，延期成员被回队', () {
    final gate = StreamDedupGate();
    final first = gate.judge('a', 0x00000000000000FF);
    final second = gate.judge('b', 0x00000000000000FE);
    expect(first.nearDup, false);
    expect(second.nearDup, true);
    final verdict = gate.resolve(const <String>{}, const {});
    expect(verdict.copyMemberIds, isEmpty);
    expect(verdict.requeueIds, ['b'], reason: 'keeper 未完成时必须回队自愈');
    expect(gate.deferredIds, ['b']);
  });
}
