// 波2 T16（结构收敛批 2026-11-08）：db 测试基建单点化——fixture 工厂与临时库
// scaffolding 归一。断言零弱化、用例零删，只收拢逐字重复的 fixture。
// 采纳清单：.internal-notes/sdd/2026-11-08-structure-convergence/task-T16-report.md
// T17 扩展：吸收 test/ui 侧十份 testPhoto/testMeta/meta 工厂（dirName/fileName/
// mediaSource/textDominant/timeSource/exifTime/isFavorite 形参；新增字段值对
// db 侧既有采纳者惰性——全库无这些字段值的断言，grep 实证见 T17 报告）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

/// makeMeta 正典 fixture（reenrich_test/pipeline_gate/reface 等六份逐字重复的
/// 收敛点）：path '/tmp/$id.jpg'、sha256 'abc$id'、dirName 'Camera'、
/// fileName '$id.jpg'，modality/thumbPath/exifTime/isFavorite 按需覆盖。
PhotoMeta testPhotoMeta(
  String id, {
  MediaModality modality = MediaModality.photo,
  String? thumbPath,
  DateTime? exifTime,
  bool isFavorite = false,
}) =>
    PhotoMeta(
      id: id,
      path: '/tmp/$id.jpg',
      sha256: 'abc$id',
      dirName: 'Camera',
      fileName: '$id.jpg',
      modality: modality,
      mediaSource: MediaSource.camera,
      textDominant: false,
      timeSource: TimeSource.exif,
      exifTime: exifTime ?? DateTime(2026, 7, 15),
      isFavorite: isFavorite,
      thumbPath: thumbPath,
    );

/// 临时库 scaffolding 单点：系统 temp 建目录 + album.db，addTearDown 自注册
/// close+删目录——采纳方删除自家 setUp 建库/tearDown 清理两段。
AppDatabase tempDb() {
  final tmp = Directory.systemTemp.createTempSync('db_kit_test');
  final db = AppDatabase.openAt(
      File('${tmp.path}${Platform.pathSeparator}album.db'));
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return db;
}
