// T8: done 计数器并发修复——验证 done 单调递增，无倒退。
// 2026-11-08 批 A T3a 复审修环：仿真计数器改为驱动生产
// enrichDoneSetFor/enrichTodoFor + 真 EnrichController 的 DB 派生分子，
// 锁的是生产语义而非仿真变量。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('done 由 DB 派生：partial 不计、重复落行不重数、单调不倒退', () async {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    final tmp = Directory.systemTemp.createTempSync('t3a_done_counter_');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    for (var i = 0; i < 10; i++) {
      db.photoMeta.upsert(PhotoMeta(
        id: 'p$i',
        path: 'p$i',
        sha256: 's$i',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumb.path,
      ));
    }
    final metas = db.photoMeta.listAll();
    Set<String> doneSet() => enrichDoneSetFor(
        db: db,
        metas: metas,
        mode: ActiveMode.cloud,
        localOcrInstalled: false,
        localFaceInstalled: false);
    int todoCount() => enrichTodoFor(metas: metas, doneSet: doneSet()).length;

    expect(todoCount(), 10);
    for (final status in ['done', 'done']) {
      db.ocrMeta.upsert(OcrRow(
          photoId: 'p0',
          text: '',
          density: 0,
          nBlocks: 0,
          status: status,
          source: 'test'));
      expect(todoCount(), 9); // 同一张重复落行不重数
    }
    // 让控制器从干净起点跑，避免与上面手工行的 doneBase 叠加。
    db.db.execute("DELETE FROM ocr_meta WHERE photo_id = 'p0'");
    expect(todoCount(), 10);

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(() {
      container.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });
    final c = container.read(enrichControllerProvider.notifier);
    c.debugClient = _OnePartialClient();
    c.debugRamp = (
      target: 2,
      start: 2,
      step: 2,
      interval: Duration.zero,
    );
    final samples = <int>[];
    container.listen(enrichControllerProvider, (_, next) {
      samples.add(next.done);
    }, fireImmediately: true);
    await c.start();
    for (var i = 1; i < samples.length; i++) {
      expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
    }
    expect(samples.length, greaterThan(2)); // 真 controller 有中间态
    expect(c.state.doneBase, 0);
    expect(c.state.totalAll, 10);
    // p0 face partial 不落行 → 仍在 todo；DB 真值 = 9/10，启动前
    // 已完成者归 doneBase，不重复计入 running 分子。
    expect(todoCount(), 1);
    expect(c.state.done, 9);
  });
}

class _OnePartialClient extends EnrichClient {
  _OnePartialClient()
      : super(url: 'http://127.0.0.1:1/api/v1/enrich', token: 'test');

  @override
  Future<bool> health() async => true;

  @override
  Future<EnrichResult> enrichOne({
    required String photoId,
    String? sha256,
    required Uint8List uploadBytes,
    required int width,
    required int height,
  }) async =>
      EnrichResult(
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
        partial: photoId == 'p0' ? const ['face:down'] : const [],
        faces: const [],
      );
}
