// T12: applyEnrichResult 四表落库事务包裹——中途抛错整段回滚，杜绝
// ocr_meta 已落而 visual_vec/photo_tag 缺失 → computeEnrichTodo 只认
// ocr_meta 行 → 半提交照片永久漏重跑的静默丢数据。
// 故障注入走 DB 层（DROP TABLE），生产代码不加测试钩子。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/enrich/enrich_client.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/db_kit.dart';

/// 全泳道成功响应：ocrVec + visualVec + tags 全带（触发四表全落）。
class _FullClient extends EnrichClient {
  _FullClient()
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
        ocrVec: Float32List(1024),
        visualVec: Float32List(1152),
        partial: const [],
        faces: const [],
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({'active_mode': 'cloud'});
    db = tempDb();
  });

  /// 视频类照片（video 分支直传首帧，不查 AssetEntity）——与
  /// enrich_done_counter_test 同款 harness。
  PhotoMeta videoPhoto(String id, String thumbPath) => PhotoMeta(
        id: id,
        path: 'p$id',
        sha256: 's$id',
        modality: MediaModality.photo,
        kind: 'video',
        thumbPath: thumbPath,
      );

  /// 建真 thumb 文件（video 分支 existsSync 门）。
  String makeThumb() {
    final dir = Directory.systemTemp.createTempSync('apply_txn_test_');
    final thumb = File('${dir.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    addTearDown(() => dir.deleteSync(recursive: true));
    return thumb.path;
  }

  /// 跑一轮云档 enrich（单 worker 确定性）。
  Future<List<String>> runEnrich() async {
    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(container.dispose);
    final c = container.read(enrichControllerProvider.notifier);
    c.debugClient = _FullClient();
    c.debugRamp = (
      target: 1,
      start: 1,
      step: 1,
      interval: Duration.zero,
    );
    return c.start();
  }

  int count(String table, String photoId) => db.db
      .select('SELECT COUNT(*) AS c FROM $table WHERE photo_id = ?',
          [photoId])
      .first['c'] as int;

  test('回滚证明：visual_vec 表缺失 → ocr_meta/ocr_full_vec 零行', () async {
    final thumb = makeThumb();
    db.photoMeta.upsert(videoPhoto('p1', thumb));
    // DB 级故障注入：删 visual_vec 表——落表序列前两笔（ocr_meta/
    // ocr_full_vec）已写，visual_vec upsert 抛 no such table，事务必须
    // 整段回滚；旧 autocommit 路径下 ocr_meta 行会残留 → 照片从此
    // 永久出 todo 漏重跑。
    db.db.execute('DROP TABLE visual_vec');

    final failed = await runEnrich();

    // 回滚铁证：ocr_meta 零行（autocommit 旧实现此处必有行）
    expect(count('ocr_meta', 'p1'), 0);
    expect(count('ocr_full_vec', 'p1'), 0);
    // 抛错未被吞：照片进 failed 而非静默成功
    expect(failed, contains('p1'));
  });

  test('happy path：ocr_meta/ocr_full_vec/visual_vec/photo_tag/face_meta 全落行', () async {
    final thumb = makeThumb();
    db.photoMeta.upsert(videoPhoto('p1', thumb));

    final failed = await runEnrich();

    expect(failed, isEmpty);
    final ocr = db.db
        .select("SELECT status, source FROM ocr_meta WHERE photo_id = 'p1'")
        .single;
    expect(ocr['status'], 'done');
    expect(ocr['source'], 'enrich_fc');
    expect(db.ocrFullVec.load('p1'), isNotNull);
    expect(db.visualVec.get('p1'), isNotNull);
    expect(db.photoTag.get('p1')!.mainTag, 0);
    // 空 faces 也写 face_meta done（n_faces=0）标记已处理
    final face = db.db
        .select("SELECT status, n_faces FROM face_meta WHERE photo_id = 'p1'")
        .single;
    expect(face['status'], 'done');
    expect(face['n_faces'], 0);
  });

  test('重复调用幂等：同输入跑两轮，各表行数不变', () async {
    final thumb = makeThumb();
    db.photoMeta.upsert(videoPhoto('p1', thumb));

    expect(await runEnrich(), isEmpty);
    final first = [
      count('ocr_meta', 'p1'),
      count('ocr_full_vec', 'p1'),
      count('visual_vec', 'p1'),
      count('photo_tag', 'p1'),
      count('face_meta', 'p1'),
    ];
    expect(first, everyElement(1));

    // ocr 行是唯一 todo 判据——删行使同一张重新入队，同输入再跑一轮
    db.db.execute("DELETE FROM ocr_meta WHERE photo_id = 'p1'");
    expect(await runEnrich(), isEmpty);

    expect(count('ocr_meta', 'p1'), first[0]);
    expect(count('ocr_full_vec', 'p1'), first[1]);
    expect(count('visual_vec', 'p1'), first[2]);
    expect(count('photo_tag', 'p1'), first[3]);
    expect(count('face_meta', 'p1'), first[4]);
  });
}
