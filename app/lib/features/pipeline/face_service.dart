/// 人脸流水线服务（2026-10-18；v7 聚类 2026-10-20）：photo 域照片 →
/// processPhoto（检测+对齐+嵌入单调用）→ 增量全连接 min-link 0.35 聚类 →
/// 收尾自省重分配（全库一次，迭代至不动）。
///
/// 失败吞掉：单张失败写 face_meta failed（reface 一键全量重跑），
/// 绝不阻断管线其它阶段。
///
/// 聚类 v7 来源（GT 2026-10-19/20 标定）：跨人 max cos 0.140、同人 med 0.757、
/// 0.35 阈值误并 0 对；v7 全量 50 人物 GT 混名 0。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;

import '../../core/db/app_database.dart';
import '../../core/db/face_dao.dart';
import '../../data/face/face_ort_client.dart';
import '../../data/enrich/enrich_client.dart';
import '../../domain/photo_meta.dart';

class FaceService {
  FaceService(this.db, this.client, this.facesDir);

  /// 聚类 v7 阈值（cos，归一化空间）。GT 标定：跨人 max 0.140、同人 med 0.757。
  static const double mergeCos = 0.35;
  /// 质心入簇阈（replay v2 四摄入序 23±1 簇；人-人质心对最大 0.361 / 猫-人 0.550）。
  static const double centroidAssignCos = 0.60;
  /// 簇级质心合并阈（同猫 0.994 实证合不上=旧缺陷；两侧余量）。
  static const double centroidMergeCos = 0.65;
  static const int maxFacesPerPhoto = 32;
  /// 收尾自省重分配最大迭代轮数。
  static const int maxRefinePasses = 10;

  final AppDatabase db;
  final FaceOrtClient? client;
  final String facesDir;

  /// 应用私有裁片目录（enrich 与回收站共用的单一来源）。
  static Future<String> defaultFacesDir() async =>
      '${(await getApplicationSupportDirectory()).path}/faces';

  /// 按照片 id 删掉 facesDir 下 `<id>#<i>.jpg` 裁片（墓碑清理用）。
  /// 只认 .jpg 且文件名含 `#`，`#` 前 id 在集合内；其它文件原样。
  /// 单文件失败只记异常类型并跳过，返回删掉的文件数。
  static int deleteCropsFor(String facesDir, Set<String> photoIds) {
    if (photoIds.isEmpty) return 0;
    final dir = Directory(facesDir);
    if (!dir.existsSync()) return 0;
    var deleted = 0;
    for (final entity in dir.listSync()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (!name.endsWith('.jpg')) continue;
      final hash = name.indexOf('#');
      if (hash <= 0 || !photoIds.contains(name.substring(0, hash))) continue;
      try {
        entity.deleteSync();
        deleted++;
      } catch (e) {
        debugPrint('[face-ingest] 裁片删除失败（跳过）: ${e.runtimeType}');
      }
    }
    return deleted;
  }

  /// 重摄入后删掉不再被行引用的旧裁片；两条摄入路径共用。
  static int _deleteStaleCrops(Set<String> before, Iterable<String?> now) {
    final kept = now.whereType<String>().toSet();
    var deleted = 0;
    for (final path in before) {
      if (kept.contains(path)) continue;
      final file = File(path);
      if (!file.existsSync()) continue;
      try {
        file.deleteSync();
        deleted++;
      } catch (e) {
        debugPrint('[face-ingest] 裁片删除失败（跳过）: ${e.runtimeType}');
      }
    }
    return deleted;
  }

  /// 消费 enrich 响应中的 faces（2026-10-20 Task 3b）：
  /// vec → 512×float32 = 2048 字节 BLOB（VecStore.encodeFloat32 idiom）；
  /// cropB64 → decode → 写 JPEG 到 facesDir（命名 ${photoId}#${index}.jpg）；
  /// bbox 已由调用方 mapFacesToOriginalSpace 映射到原图空间；
  /// 逐脸容错：单脸失败吞掉不抛整轮（沿用 processAll idiom）。
  /// 幂等：delete-then-insert 同 photoId 的旧行（insertFaces 既有语义）。
  /// 聚类/persons 链零改动（_PersonTable 复用）。
  Future<void> ingestFaces(
    String photoId,
    List<EnrichFace> faces,
    int origW,
    int origH,
  ) async {
    Directory(facesDir).createSync(recursive: true);
    final persons = _PersonTable(db);
    final rows = <FaceRow>[];
    var nFailedFaces = 0; // 逐脸失败计数（全灭→status=failed，下轮重试）
    for (var i = 0; i < faces.length; i++) {
      try {
        final f = faces[i];
        // vec → 2048-byte BLOB（512 × float32 little-endian）
        if (f.vec.length != 512) {
          debugPrint('[face-ingest] skip $photoId#$i: vec dim ${f.vec.length} != 512');
          nFailedFaces++;
          continue;
        }
        // cropB64 → JPEG 文件
        final faceId = '$photoId#$i';
        final alignedPath = '$facesDir/$faceId.jpg';
        if (f.cropB64.isNotEmpty) {
          try {
            final bytes = base64Decode(f.cropB64);
            File(alignedPath).writeAsBytesSync(bytes);
          } catch (e) {
            debugPrint('[face-ingest] skip $photoId#$i: crop decode $e');
            nFailedFaces++;
            continue;
          }
        }
        // bbox 已在原图空间（调用方 mapFacesToOriginalSpace 完成）
        final bbox = f.bboxMid; // [x1, y1, x2, y2] 原图空间
        final vec32 = Float32List.fromList(f.vec);
        final pid = persons.assignCentroid(vec32,
            faceId: faceId,
            area: (bbox[2] - bbox[0]) * (bbox[3] - bbox[1]),
            score: f.score,
            eyeRatio: f.eyeRatio);
        rows.add(FaceRow(
          id: faceId,
          photoId: photoId,
          personId: pid,
          vec: vec32,
          score: f.score,
          bbox: bbox,
          alignedPath: alignedPath,
          eyeRatio: f.eyeRatio,
        ));
      } catch (e) {
        debugPrint('[face-ingest] skip $photoId#$i: $e');
        nFailedFaces++;
      }
    }
    // 幂等：delete-then-insert（insertFaces 既有语义）
    final before = db.faceDao.alignedPathsOfPhoto(photoId).toSet();
    db.faceDao.insertFaces(rows, photoId: photoId);
    _deleteStaleCrops(before, rows.map((r) => r.alignedPath));
    // 响应声称有脸但逐脸全灭（rows 空）→ 写 failed 让下轮重试，
    // 不与「真无脸」混淆；部分成功仍写 done——部分失败若写 failed
    // 会让同张照片被 donePhotoIds 口径无限重跑（部分产出有效）。
    final status = (faces.isNotEmpty && rows.isEmpty) ? 'failed' : 'done';
    if (status == 'failed') {
      debugPrint('[face-ingest] $photoId: $nFailedFaces/${faces.length} 脸全失败 → failed 待重试');
    }
    db.faceDao.upsertMeta(
        FaceMetaRow(photoId: photoId, status: status, nFaces: rows.length));
  }

  /// 进程内重入守卫（#229）：全库扫描不可重入——上一轮未结束再进来会
  /// 双跑同一批 todo 并交错写 face/person 表。重入调用直接拒绝（返回 0，
  /// 不抛——调用方按 face_meta 状态表读结果，返回值非成功判据）。
  bool _running = false;

  /// 返回值口径（#27 显式化）：**本轮尝试处理的照片数**（含失败张），
  /// 不是成功数——逐张成败在 face_meta.status 逐行落账（done/failed），
  /// 全灭轮同样返回 todo.length（只是跳过收尾自省并落诊断日志）。
  /// 调用方不得把返回值当「成功完成数」读。
  Future<int> processAll() async {
    if (_running) {
      debugPrint('[face] processAll 重入被拒（上一轮未结束）');
      return 0;
    }
    _running = true;
    try {
      // 断点续跑跳过口径：只跳 status='done'，failed 行下轮重试
      // （faceMetaIds 无 status 过滤，failed 曾被永久跳过）。
      final done = db.faceDao.donePhotoIds();
      final todo = <PhotoMeta>[];
      for (final m in db.photoMeta.listAll()) {
        if (m.modality != MediaModality.photo) continue;
        if (done.contains(m.id)) continue;
        if (m.path.isEmpty) continue;
        todo.add(m);
      }
      if (todo.isEmpty) return 0;
      Directory(facesDir).createSync(recursive: true);
      var failed = 0;
      for (final m in todo) {
        try {
          await _processOne(m);
        } catch (e) {
          failed++;
          db.faceDao.upsertMeta(
              FaceMetaRow(photoId: m.id, status: 'failed', nFaces: 0));
          debugPrint('[face] fail ${m.id}: $e');
        }
      }
      // #27：全灭=零有效产出——跳过全库收尾自省（O(F²·P) 对空/残表面跑
      // 纯属浪费），并显式落一行可诊断日志，避免「返回 N」被读成成功形状。
      if (failed == todo.length) {
        debugPrint('[face] processAll 全灭：${todo.length} 张全部失败，跳过收尾自省');
        return todo.length;
      }
      // 收尾自省重分配：全库跑一次（GT v7 配方，绝不逐照片跑）。
      _refineSettlement();
      return todo.length;
    } finally {
      _running = false;
    }
  }

  Future<void> _processOne(PhotoMeta m) async {
    // client 仅 processAll 链使用；ingestFaces 不调用 client。
    if (client == null) {
      throw StateError('FaceService.client is null — processAll requires a non-null client');
    }
    // photo_meta.path 存的是 relativePath（目录如 "DCIM/Camera/"），
    // 真机须通过 AssetEntity.fromId 解出全路径。
    var imagePath = m.path;
    try {
      final entity = await AssetEntity.fromId(m.id);
      final origin = await entity?.file;
      if (origin != null && await origin.exists()) imagePath = origin.path;
    } catch (_) {
      // 离线测试/无平台通道：退回 m.path。
    }
    final result = await client!.processPhoto(imagePath);
    var faces = result.faces;
    // 截断到 maxFacesPerPhoto（oob 守卫已在 processPhoto 内完成）。
    if (faces.length > maxFacesPerPhoto) {
      faces = faces.sublist(0, maxFacesPerPhoto);
    }
    final persons = _PersonTable(db);
    final rows = <FaceRow>[];
    for (var i = 0; i < faces.length; i++) {
      final f = faces[i];
      final faceId = '${m.id}#$i';
      final aligned = '$facesDir/$faceId.jpg';
      // 写 aligned JPEG 到 facesDir（processPhoto 返回的字节）。
      File(aligned).writeAsBytesSync(f.alignedJpeg);
      final pid = persons.assign(f.vec,
          faceId: faceId, area: (f.bbox[2] - f.bbox[0]) * (f.bbox[3] - f.bbox[1]),
          score: f.score, eyeRatio: f.eyeRatio);
      rows.add(FaceRow(
          id: faceId,
          photoId: m.id,
          personId: pid,
          vec: f.vec,
          score: f.score,
          bbox: f.bbox,
          alignedPath: aligned,
          eyeRatio: f.eyeRatio));
    }
    final before = db.faceDao.alignedPathsOfPhoto(m.id).toSet();
    db.faceDao.insertFaces(rows, photoId: m.id);
    _deleteStaleCrops(before, rows.map((r) => r.alignedPath));
    db.faceDao.upsertMeta(
        FaceMetaRow(photoId: m.id, status: 'done', nFaces: rows.length));
  }

  /// 收尾自省重分配（v7 配方）：每张脸重查对其它 person 全体成员的最小余弦，
  /// 存在「严格高于其现簇最小值且 ≥0.35」者则挪过去，循环至无人再动（上限 10 轮）。
  /// 单例脸现簇最小值视为无约束——任何对全体成员 ≥0.35 的目标簇即可并入。
  /// 绝不逐照片跑（模拟实证会在早期状态锁错、拆散真人簇）。
  void _refineSettlement() {
    final touched = {
      for (final p in db.faceDao.listPersons()) if (p.userTouched) p.id,
    };
    for (var pass = 0; pass < maxRefinePasses; pass++) {
      var moved = false;
      // 稳定序：按 faceId 排序（确定性）。
      final allFaces = db.faceDao.listAllFaces();
      // 构建 person→成员向量 内存视图。
      final personVecs = <String, List<Float32List>>{};
      for (final f in allFaces) {
        personVecs.putIfAbsent(f.personId, () => []).add(f.vec);
      }
      for (final f in allFaces) {
        // 用户拆分/合并过的源脸不参与本轮自动自省（内存与落库一致）。
        if (touched.contains(f.personId)) continue;
        final currentMembers = personVecs[f.personId] ?? [];
        // 当前簇最小 cos（单例=无约束=-infinity）。
        double currentMin;
        if (currentMembers.length <= 1) {
          currentMin = -double.infinity;
        } else {
          currentMin = 1.0;
          for (final other in currentMembers) {
            if (identical(other, f.vec)) continue;
            final c = _cos(f.vec, other);
            if (c < currentMin) currentMin = c;
          }
        }
        // 找最优目标：对每个其它 person，算 min cos 到其全体成员。
        String? bestTarget;
        var bestMin = currentMin;
        for (final entry in personVecs.entries) {
          if (entry.key == f.personId || touched.contains(entry.key)) continue;
          final members = entry.value;
          if (members.isEmpty) continue;
          var minToTarget = 1.0;
          for (final m in members) {
            final c = _cos(f.vec, m);
            if (c < minToTarget) minToTarget = c;
          }
          // 须 ≥0.35 且严格高于现簇最小值。
          if (minToTarget >= mergeCos && minToTarget > bestMin) {
            bestMin = minToTarget;
            bestTarget = entry.key;
          }
        }
        if (bestTarget != null) {
          // 挪动：UPDATE face.person_id。
          db.faceDao.moveFaceToPerson(f.id, bestTarget, enforceUserTouched: true);
          // 更新内存视图。
          personVecs[f.personId]!.removeWhere((v) => identical(v, f.vec));
          personVecs[bestTarget]!.add(f.vec);
          // 被清空的 person 行删除。
          if (personVecs[f.personId]!.isEmpty) {
            db.faceDao.deletePerson(f.personId, enforceUserTouched: true);
            personVecs.remove(f.personId);
          }
          moved = true;
        }
      }
      if (!moved) break;
    }
  }

  static double _cos(Float32List a, Float32List b) {
    var dot = 0.0, na = 0.0, nb = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      na += a[i] * a[i];
      nb += b[i] * b[i];
    }
    if (na <= 0 || nb <= 0) return -1;
    return dot / (math.sqrt(na) * math.sqrt(nb));
  }

  /// 质心合并通道：扫描全库 person 对，质心 cos ≥ centroidMergeCos 的最大对合并，
  /// 循环至无对可合。确定性：排序 id 序，cos 相同时字典序小的 id 为合并目标；
  /// 幸存者优先取具名者（用户命名不因合并丢失，#55），否则大簇/字典序小者存活。
  /// 公开合并入口（L5 在批末调度调用）：实例方法、零参数、void，
  /// 可被 fake 覆写计数。每次进入按人只算一次质心；合并后缓存增量更新，
  /// 配对比较中不重算（跨轮允许下一轮重算一次）。
  void runCentroidMergePass() {
    while (true) {
      final allFaces = db.faceDao.listAllFaces();
      if (allFaces.isEmpty) return;
      final personVecs = <String, List<Float32List>>{};
      for (final f in allFaces) {
        personVecs.putIfAbsent(f.personId, () => []).add(f.vec);
      }
      if (personVecs.length < 2) return;
      final touched = {
        for (final p in db.faceDao.listPersons()) if (p.userTouched) p.id,
      };
      // 每轮一次：P 个质心，配对循环只读缓存。
      final centroids = <String, Float32List>{
        for (final entry in personVecs.entries)
          entry.key: _centroidOf(entry.value),
      };
      final cids = personVecs.keys.toList()..sort();
      String? bestA, bestB;
      var bestCos = centroidMergeCos;
      for (var x = 0; x < cids.length; x++) {
        if (touched.contains(cids[x])) continue;
        for (var y = x + 1; y < cids.length; y++) {
          if (touched.contains(cids[y])) continue;
          final c = _cos(centroids[cids[x]]!, centroids[cids[y]]!);
          if (c > bestCos) {
            bestCos = c;
            bestA = cids[x];
            bestB = cids[y];
          }
        }
      }
      if (bestA == null || bestB == null) return;
      // 幸存者选择（#55，2026-11-10 数据完整性批）：具名人物优先存活——
      // 用户命名是不可再生的数据，不允许被更大的未名簇静默吞掉（吞掉后
      // find_photos_by_person 按名寻址从此失效）；双方具名或双方未名时
      // 维持原规则（大簇吸收，等大字典序小的 id 存活）。
      final rows = {for (final p in db.faceDao.listPersons()) p.id: p};
      final aNamed = (rows[bestA]?.name?.isNotEmpty) ?? false;
      final bNamed = (rows[bestB]?.name?.isNotEmpty) ?? false;
      final bigLen = personVecs[bestA]!.length;
      final smallLen = personVecs[bestB]!.length;
      final big = (aNamed != bNamed)
          ? (aNamed ? bestA : bestB)
          : ((bigLen > smallLen) ||
                  (bigLen == smallLen && bestA.compareTo(bestB) < 0)
              ? bestA
              : bestB);
      final small = big == bestA ? bestB : bestA;
      // 防御：若幸存者/候选被标记（不应发生），停止本轮自动合并。
      if (touched.contains(big) || touched.contains(small)) return;
      final moved = allFaces.where((f) => f.personId == small).toList();
      for (final f in moved) {
        db.faceDao.moveFaceToPerson(f.id, big);
      }
      final mergedVecs = [...personVecs[big]!, ...personVecs[small]!];
      // 合并后幸存者质心只算一次：缓存与落库共用同一结果。
      final mergedCentroid = _centroidOf(mergedVecs);
      centroids[big] = mergedCentroid;
      centroids.remove(small);
      db.faceDao.updatePerson(big,
          size: mergedVecs.length, centroid: mergedCentroid);
      // 仅当 survivor 无 cover 时继承（rows 为挪脸前快照；挪脸只改
      // face.person_id，不动 name/cover 指针）。
      final bigRow = rows[big]!;
      final smallRow = rows[small]!;
      if (bigRow.coverFaceId == null && smallRow.coverFaceId != null) {
        db.faceDao.updatePerson(big, coverFaceId: smallRow.coverFaceId);
      }
      db.faceDao.deletePerson(small);
    }
  }

  /// 质心：均值 → L2 归一化。零范数守卫（返回均值原值）。
  static Float32List _centroidOf(List<Float32List> vecs) {
    if (vecs.isEmpty) return Float32List(0);
    final dim = vecs.first.length;
    final sum = Float32List(dim);
    for (final v in vecs) {
      for (var i = 0; i < dim; i++) {
        sum[i] += v[i];
      }
    }
    var n = 0.0;
    for (final x in sum) {
      n += x * x;
    }
    n = math.sqrt(n);
    if (n <= 0) return Float32List.fromList(sum);
    return Float32List.fromList([for (final x in sum) x / n]);
  }
}

/// 人物表内存视图：增量全连接 min-link 0.35（v7 配方）。
/// 选簇=对候选 person 全体成员最小余弦最大者，入簇须该最小值 ≥0.35，
/// 否则另立新 person（质心退出决策；弱链进不来）。
class _PersonTable {
  _PersonTable(this.db);
  final AppDatabase db;
  final List<(String id, List<Float32List> members, String? cover,
      double coverQuality)> _persons = [];
  // 具名空人物的历史质心：全灭重摄入后按身份证据归位（不靠猜名字复用）。
  final Map<String, Float32List> _emptyNamedCentroids = {};
  final Set<String> _touched = {};
  bool _loaded = false;

  void _load() {
    if (_loaded) return;
    _loaded = true;
    // listPersons 读时自愈旧库损坏的 cover（删除遗留 / 脸易主）；
    // 所有 UI 与摄入通道共用同一数据源修复，faceById().first 不会再抛。
    for (final p in db.faceDao.listPersons()) {
      if (p.userTouched) _touched.add(p.id);
      var bestQuality = 0.0;
      final coverFaceId = p.coverFaceId;
      if (coverFaceId != null) {
        // 容错而非吞异常：BLOB 解码错误仍须暴露，仅缺行降级。
        final f = db.faceDao.findFaceById(coverFaceId);
        if (f != null) {
          final area = (f.bbox[2] - f.bbox[0]) * (f.bbox[3] - f.bbox[1]);
          bestQuality = f.score * f.eyeRatio * area;
        }
      }
      // 加载该 person 的全部脸向量。
      final faces = db.faceDao.facesOfPerson(p.id);
      final vecs = [for (final f in faces) f.vec];
      _persons.add((p.id, vecs, coverFaceId, bestQuality));
      if (p.name != null && vecs.isEmpty && p.centroid.isNotEmpty) {
        _emptyNamedCentroids[p.id] = Float32List.fromList(p.centroid);
      }
    }
  }

  String assign(Float32List vec,
      {required String faceId, required double area,
      required double score, required double eyeRatio}) {
    _load();
    final quality = score * eyeRatio * area;
    // 全连接 min-link：对每个 person 算 min cos 到其全体成员。
    var bestIdx = -1;
    var bestMin = -1.0;
    for (var i = 0; i < _persons.length; i++) {
      final members = _persons[i].$2;
      if (members.isEmpty) continue;
      var minCos = 1.0;
      for (final m in members) {
        final c = FaceService._cos(vec, m);
        if (c < minCos) minCos = c;
      }
      if (minCos > bestMin) {
        bestMin = minCos;
        bestIdx = i;
      }
    }
    if (bestIdx >= 0 && bestMin >= FaceService.mergeCos) {
      final p = _persons[bestIdx];
      p.$2.add(vec);
      final newCover = quality > p.$4 ? faceId : p.$3;
      _persons[bestIdx] = (p.$1, p.$2, newCover, p.$4 > quality ? p.$4 : quality);
      // 更新 person 行（size 从 members.length 取）。
      db.faceDao.updatePerson(p.$1, size: p.$2.length);
      if (quality > p.$4) {
        db.faceDao.updatePerson(p.$1, coverFaceId: faceId);
      }
      return p.$1;
    }
    // 新建 person。
    final num = db.faceDao.nextPersonNumber();
    final id = 'p${num.toString().padLeft(4, '0')}';
    _persons.add((id, [vec], faceId, quality));
    db.faceDao.insertPerson(PersonRow(
        id: id,
        name: null,
        centroid: Float32List.fromList(vec), // 单例质心=自身
        size: 1,
        coverFaceId: faceId));
    return id;
  }

  /// 质心分配：对每个 person 算 vec 到其质心的 cos，取最大者；须 ≥ centroidAssignCos 才入簇，
  /// 否则新建 person。与 assign 共享 cover/size 簿记，额外写回质心。
  String assignCentroid(Float32List vec,
      {required String faceId, required double area,
      required double score, required double eyeRatio}) {
    _load();
    final quality = score * eyeRatio * area;
    var bestIdx = -1;
    var bestCos = FaceService.centroidAssignCos;
    for (var i = 0; i < _persons.length; i++) {
      final members = _persons[i].$2;
      if (members.isEmpty || _touched.contains(_persons[i].$1)) continue;
      final c = FaceService._cos(vec, FaceService._centroidOf(members));
      if (c > bestCos) {
        bestCos = c;
        bestIdx = i;
      }
    }
    // 空具名人物只在历史质心能证明身份时收留新脸；无证据绝不挂载，
    // 避免把陌生人的脸写进用户名下，也避免两个具名人物互相抢脸。
    if (bestIdx < 0) {
      String? adoptId;
      var adoptCos = FaceService.centroidAssignCos;
      for (final p in _persons) {
        final saved = _emptyNamedCentroids[p.$1];
        if (p.$2.isNotEmpty || saved == null || _touched.contains(p.$1)) continue;
        final c = FaceService._cos(vec, saved);
        if (c > adoptCos) {
          adoptCos = c;
          adoptId = p.$1;
        }
      }
      if (adoptId != null) {
        final i = _persons.indexWhere((p) => p.$1 == adoptId);
        final p = _persons[i];
        p.$2.add(vec);
        _persons[i] = (p.$1, p.$2, faceId, quality);
        _emptyNamedCentroids.remove(adoptId);
        db.faceDao.updatePerson(adoptId,
            size: 1,
            centroid: Float32List.fromList(vec),
            coverFaceId: faceId);
        return adoptId;
      }
    }
    if (bestIdx >= 0) {
      final p = _persons[bestIdx];
      p.$2.add(vec);
      final newCover = quality > p.$4 ? faceId : p.$3;
      _persons[bestIdx] = (p.$1, p.$2, newCover, p.$4 > quality ? p.$4 : quality);
      db.faceDao.updatePerson(p.$1,
          size: p.$2.length,
          centroid: FaceService._centroidOf(p.$2));
      if (quality > p.$4) {
        db.faceDao.updatePerson(p.$1, coverFaceId: faceId);
      }
      return p.$1;
    }
    // 新建 person。
    final num = db.faceDao.nextPersonNumber();
    final id = 'p${num.toString().padLeft(4, '0')}';
    _persons.add((id, [vec], faceId, quality));
    db.faceDao.insertPerson(PersonRow(
        id: id,
        name: null,
        centroid: Float32List.fromList(vec),
        size: 1,
        coverFaceId: faceId));
    return id;
  }
}
