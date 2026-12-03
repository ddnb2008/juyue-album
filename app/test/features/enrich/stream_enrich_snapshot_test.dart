/// T2（2026-11-22 管线批）：流式槽位级表快照穿透 _runCore。
/// 四件：①同批无逐张全表重读（中途改 DB，快照仍生效）②同 id 二次入队
/// 不重复上传/进度不回退 ③skipMap 成员本轮不调 API ④全轮 start 语义不变。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart' show MergeGroup;
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SpyClient extends EnrichClient {
  _SpyClient() : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');
  final List<String> calls = [];
  void Function(String)? onCall;

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async {
    calls.add(photoId);
    onCall?.call(photoId);
    return EnrichResult(
      tags: const [
        ['示例', 0.9]
      ],
      top: '示例',
      mainTag: 0,
      ocrText: '',
      nBlocks: 0,
      meanScore: 0,
      density: 0,
      ocrVec: null,
      visualVec: Float32List(1152),
      partial: const [],
      faces: const [],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late ProviderContainer container;
  late File thumb;

  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
    tmp = Directory.systemTemp.createTempSync('t2_snapshot_test');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    container.dispose();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  ProviderContainer makeContainer() {
    for (final id in ['p0', 'p1', 'p2', 'p3']) {
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: '$id.jpg',
        sha256: 's$id',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
      ));
    }
    container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    return container;
  }

  test('① 槽位快照不受轮中 DB 变更影响（无逐张全表重读）', () async {
    makeContainer();
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _SpyClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );
    // 首次 API 调用后插入 skipMap：旧实现下一张重新 loadSkipMap 会跳过 p1；
    // 快照实现沿用启动时 skipMap，p1 照常上传。
    spy.onCall = (_) {
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'p1', keepId: 'p0', stage: 's1'),
      ]);
    };
    final q = StreamEnrichQueue();
    q.enqueue(['p0', 'p1']);
    q.close();
    await c.runStreamBatch(q);
    expect(spy.calls, unorderedEquals(['p0', 'p1']),
        reason: '槽位启动时快照 skipMap，不再每张重读全表');
  });

  test('② 同 id 二次入队不重复 API，进度不回退', () async {
    makeContainer();
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _SpyClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );
    final q = StreamEnrichQueue();
    final progress = <int>[];
    q.enqueue(['p0', 'p0']);
    q.close();
    await c.runStreamBatch(q, onProgress: progress.add);
    expect(spy.calls, ['p0'], reason: 'baselineDone 增量刷新，重复 id 不重传');
    expect(progress, isNotEmpty);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
  });

  test('③ skipMap 成员本轮不调 API', () async {
    makeContainer();
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'p2', keepId: 'p0', stage: 's1'),
    ]);
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _SpyClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );
    final q = StreamEnrichQueue();
    q.enqueue(['p2', 'p3']);
    q.close();
    await c.runStreamBatch(q);
    expect(spy.calls, ['p3'], reason: '快照中的 skipMap 成员仍被跳过');
  });

  test('④ 全轮 start 路径不受快照影响（既有语义不变）', () async {
    makeContainer();
    final c = container.read(enrichControllerProvider.notifier);
    final spy = _SpyClient();
    c.debugClient = spy;
    c.debugRamp = (
      target: 2,
      start: 2,
      step: 2,
      interval: Duration.zero,
    );
    await c.start();
    expect(spy.calls, unorderedEquals(['p0', 'p1', 'p2', 'p3']));
    expect(db.ocrMeta.donePhotoIds().length, 4);
  });
}
