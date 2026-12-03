// 波2 T19（结构收敛批 2026-11-08）：local_mode enrich 测试基建单点化——
// fake 词表/恒等矩阵/真迁移建库/共享视觉 fake 嵌入器归一。用例零删、断言零弱化。
// 采纳清单：.internal-notes/sdd/2026-11-08-structure-convergence/task-T19-report.md

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_full_vec_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/core/db/photo_tag_dao.dart';
import 'package:juyue_album/core/db/vec_store.dart';
import 'package:juyue_album/features/local_mode/egg_vision_embed.dart';
import 'package:juyue_album/features/local_mode/local_enrich_runner.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

/// 共享 fake 词表（runner_test「rawTags tags come from vocab」断言直接引用）。
const List<String> fakeVocab = ['tag_a', 'tag_b', 'tag_c', 'tag_d'];

/// rows×768 恒等形矩阵（前 rows 行单位向量，余零行）。
Float32List _identityMatrix(int rows) => Float32List.fromList([
  for (var row = 0; row < rows; row++)
    for (var col = 0; col < 768; col++)
      if (col == row) 1.0 else 0.0,
]);

/// 共享 fake 视觉嵌入器：恒返 768 维向量（前 8 维=1..8）。
/// [shouldFail]=无条件抛；[failOn]=按 imagePath 文件名（去扩展名）命中抛——
/// 原 cancel_test failOnPhotos / runner_test shouldFail 两形态合一。
class FakeEggVisionEmbed implements EggVisionEmbed {
  FakeEggVisionEmbed({Set<String> failOn = const {}})
    : failOn = Set<String>.of(failOn);

  bool shouldFail = false;
  Set<String> failOn;

  @override
  String get visionModelPath => '/fake/vision.onnx';

  @override
  String get textModelPath => '/fake/text.onnx';

  @override
  Future<Float32List> embed(String imagePath) async {
    final photoId = imagePath.split('/').last.split('.').first;
    if (shouldFail || failOn.contains(photoId)) {
      throw StateError('embed failed for $photoId');
    }
    return Float32List.fromList(
      List.generate(768, (i) => i < 8 ? (i + 1).toDouble() : 0.0),
    );
  }
}

/// local enrich 测试 fixture：真迁移建库（AppDatabase.openAt，手写 CREATE TABLE
/// 与真迁移脱同步的漂移风险结构性消除）+ fake 资产注入（debugSetAssets）+
/// 共享 DAO/嵌入器把手。清理自注册 addTearDown（close+删目录+debugClearAssets），
/// 采纳方免建库/清理两段脚手架。
///
/// ocrFullVecDao 恒 expectedDim 768（egg 文本塔；openAt 对空表推断 1024，
/// load 解码校验按写入侧维度对齐）。
class LocalEnrichFixture {
  LocalEnrichFixture._(
    this.db,
    this.photoTagDao,
    this.visualVecStore,
    this.ocrMetaDao,
    this.ocrFullVecDao,
    this.embed,
  );

  /// 裸库把手（直 SELECT 计数/断言用）。
  final sqlite3.Database db;
  final PhotoTagDao photoTagDao;
  final VecStore visualVecStore;
  final OcrMetaDao ocrMetaDao;
  final OcrFullVecDao ocrFullVecDao;
  final FakeEggVisionEmbed embed;
}

/// 建库+注资+把手一停。须在测试/ setUp 上下文中调用（addTearDown 自注册）。
LocalEnrichFixture localEnrichFixture({Set<String> failOn = const {}}) {
  final tmp = Directory.systemTemp.createTempSync('local_enrich_fixture');
  final appDb = AppDatabase.openAt(
    File('${tmp.path}${Platform.pathSeparator}album.db'),
  );
  LocalEnrichRunner.debugSetAssets(
    fakeVocab,
    _identityMatrix(4),
    _identityMatrix(8),
  );
  addTearDown(() {
    LocalEnrichRunner.debugClearAssets();
    appDb.close();
    tmp.deleteSync(recursive: true);
  });
  return LocalEnrichFixture._(
    appDb.db,
    appDb.photoTag,
    appDb.visualVec,
    appDb.ocrMeta,
    OcrFullVecDao(appDb.db, expectedDim: 768),
    FakeEggVisionEmbed(failOn: failOn),
  );
}
