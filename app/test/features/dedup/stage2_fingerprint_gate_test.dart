/// 规模余项 S1：stage2 内容指纹门——无变化轮跳过全量配对并从旁车恢复并集。
/// 零真实密钥/网络：走本机配对；向量 a/b 近共线（cos≈0.9992）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show DebugPrintCallback, debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/dedup/dedup_pre.dart';

PhotoMeta _meta(String id) => PhotoMeta(
      id: id,
      path: id,
      sha256: 'sha-$id',
      modality: MediaModality.photo,
      mediaSource: MediaSource.camera,
    );

void main() {
  late Directory tmp;
  late AppDatabase db;
  late DebugPrintCallback originalDebugPrint;
  final logs = <String>[];
  late File sidecar;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('dedup_s1_gate');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}n.db'));
    sidecar = File('${db.file.path}.dedup2.json');
    originalDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
    // 本地路径（无 transport 注入）：a/b 近共线真聚组，d 加入后真进并集。
    // 云路径另由既有 dedup_neardup_cloud_test.dart 覆盖。
    nearDupTransportOverride = null;
    nearDupUrlOverride = '';
    debugStage2Computes = 0;
    for (final id in ['a', 'b', 'c']) {
      db.photoMeta.upsert(_meta(id));
    }
    db.visualVec.upsert('a', Float32List.fromList([1.0, 0.0]));
    db.visualVec.upsert('b', Float32List.fromList([0.999, 0.04]));
    db.visualVec.upsert('c', Float32List.fromList([0.0, 1.0]));
  });

  tearDown(() {
    debugPrint = originalDebugPrint;
    nearDupTransportOverride = null;
    nearDupUrlOverride = null;
    db.close();
    logs.clear();
    tmp.deleteSync(recursive: true);
  });

  test('S1-a 内容未变：第二次 rebuildMergeStage2 跳过计算、dedup_merge 仍是并集', () async {
    final first = await rebuildMergeStage2(db);
    expect(debugStage2Computes, 1);
    expect(first, (1, 1));
    expect(db.dedupMerge.loadSkipMap(), {'b': 'a'});
    expect(sidecar.existsSync(), isTrue);

    final second = await rebuildMergeStage2(db);
    expect(debugStage2Computes, 1);
    expect(second, first);
    expect(db.dedupMerge.loadSkipMap(), {'b': 'a'});
    expect(logs.any((l) => l.contains('stage2 跳过（内容未变）')), isTrue);
  });

  test('S1-b stage1 清表后跳过的 stage2 把并集写回', () async {
    await rebuildMergeStage2(db);
    final before = Map<String, String>.from(db.dedupMerge.loadSkipMap());
    expect(before, isNotEmpty);

    // 夹具无哈希：stage1 整表清空（replaceAll 的语义）。
    await rebuildMergeStage1(db);
    expect(db.dedupMerge.loadSkipMap(), isEmpty);

    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 1);
    expect(db.dedupMerge.loadSkipMap(), before);
  });

  test('S1-c 新增向量后重算并覆写旁车文件', () async {
    await rebuildMergeStage2(db);
    final oldKey = (jsonDecode(sidecar.readAsStringSync()) as Map)['k'];
    db.photoMeta.upsert(_meta('d'));
    db.visualVec.upsert('d', Float32List.fromList([1.0, 0.02]));

    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 2);
    final afterAdd = db.dedupMerge.loadSkipMap();
    expect(afterAdd.values, contains('d'),
        reason: 'd≈a 进同组，质心最近者为代表 d');
    final newKey = (jsonDecode(sidecar.readAsStringSync()) as Map)['k'];
    expect(newKey, isNot(oldKey));

    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 2);
    expect(db.dedupMerge.loadSkipMap(), afterAdd);
  });

  test('S1-d 旁车文件损坏或版本不符：忽略并重算', () async {
    await rebuildMergeStage2(db);
    sidecar.writeAsStringSync('garbage {{{');
    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 2);

    final decoded = jsonDecode(sidecar.readAsStringSync()) as Map<String, Object?>;
    decoded['v'] = 0;
    sidecar.writeAsStringSync(jsonEncode(decoded));
    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 3);
  });

  test('S1-e force=true 无视指纹重算', () async {
    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 1);
    await rebuildMergeStage2(db, force: true);
    expect(debugStage2Computes, 2);
    expect(db.dedupMerge.loadSkipMap(), {'b': 'a'});
  });

  test('S1-f 同 id 覆盖向量后重算（行数与 created_at 都不变）', () async {
    await rebuildMergeStage2(db);
    final countBefore = db.db
        .select('SELECT COUNT(*) c, MAX(created_at) m FROM visual_vec')
        .first;
    final oldKey = (jsonDecode(sidecar.readAsStringSync()) as Map)['k'];
    db.visualVec.upsert('a', Float32List.fromList([0.2, 0.98]));
    final countAfter = db.db
        .select('SELECT COUNT(*) c, MAX(created_at) m FROM visual_vec')
        .first;
    expect(countAfter['c'], countBefore['c']);
    expect(countAfter['m'], countBefore['m']);

    await rebuildMergeStage2(db);
    expect(debugStage2Computes, 2);
    final newKey = (jsonDecode(sidecar.readAsStringSync()) as Map)['k'];
    expect(newKey, isNot(oldKey));
  });
}
