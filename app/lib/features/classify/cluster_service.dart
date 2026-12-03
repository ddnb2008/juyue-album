/// S4c 贪心聚类（离线定参 T*=0.45，cluster_sweep.py F1 0.364/173 簇）。
///
/// 口径：按 exif_time 升序贪心——cos(photo, centroid) ≥ T 并入（质心
/// 滑动更新），否则新建簇；无时间的排最后。文字类豁免（P0 三通道
/// 仲裁：文字 > 视觉——OCR density≥τ 的截图/文档强制归文字簇，不进
/// 视觉聚类，S4c 最小实现：暂以 modality 判定豁免）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../core/utils/img_hash.dart' show lapVarOfThumb;
import 'domain_cluster.dart';

/// T3 性能测试计数器（测试可见，生产代码不使用）
/// ponytail: 全局计数器，仅用于性能测试门禁；非线程安全（单线程测试环境）
int testNormalizeCount = 0;
int testDotCount = 0;

/// 检索链 v3 簇代表选取（P0 build_cluster_reps.py 口径 + android
/// tie-break 适配）：cos(member, centroid) 最大者；[repTieBand] 并列带内
/// 用 lapVar（清晰度）决胜负——android 无 P0 photo_quality 分，用拉普拉斯
/// 方差替代（同数量级启发式，只影响并列带的排序不影响主判据）。
/// [thumbPaths] 缺失的成员 lapVar=0（不参与并列带竞争，主判据仍有效）。
String? pickRep({
  required List<String> memberIds,
  required List<Float32List> vectors,
  required Float32List centroid,
  required Map<String, String> thumbPaths,
  double tieBand = AppConfig.repTieBand,
}) {
  if (memberIds.isEmpty) return null;
  final cent = _normalize(centroid);
  final cos = <double>[];
  for (var i = 0; i < memberIds.length; i++) {
    cos.add(_dot(_normalize(vectors[i]), cent));
  }
  var best = 0;
  for (var i = 1; i < memberIds.length; i++) {
    if (cos[i] > cos[best]) best = i;
  }
  // 并列带：cos >= best-tieBand 的成员里 lapVar 最大者。
  final band = <int>[best];
  for (var i = 0; i < memberIds.length; i++) {
    if (i != best && cos[i] >= cos[best] - tieBand) band.add(i);
  }
  if (band.length == 1) return memberIds[best];
  var win = band[0];
  var winLv = -1.0;
  for (final i in band) {
    final lv = lapVarOfThumb(thumbPaths[memberIds[i]]);
    if (lv > winLv) {
      winLv = lv;
      win = i;
    }
  }
  return memberIds[win];
}

/// 增量路径代表维护：并入后质心已滑动更新，全体成员向量在手——按新
/// 质心重算 cos，超 [tieBand] 才换人（带内保持 [currentRep] 稳定性优先；
/// 不重算 lap-var，解码成本只付全量重聚类一次）。
String? pickRepIncremental({
  required List<String> memberIds,
  required List<Float32List> vectors,
  required Float32List centroid,
  required String? currentRep,
  double tieBand = AppConfig.repTieBand,
}) {
  if (memberIds.isEmpty) return currentRep;
  final cent = _normalize(centroid);
  var best = 0;
  var bestCos = -1.0;
  for (var i = 0; i < memberIds.length; i++) {
    final c = _dot(_normalize(vectors[i]), cent);
    if (c > bestCos) {
      bestCos = c;
      best = i;
    }
  }
  // 现任在并列带内 → 保持（不折腾）。
  if (currentRep != null) {
    final ci = memberIds.indexOf(currentRep);
    if (ci >= 0 && cosWithin(vectors[ci], cent, bestCos, tieBand)) {
      return currentRep;
    }
  }
  return memberIds[best];
}

bool cosWithin(Float32List v, Float32List cent, double target, double band) {
  return (_dot(_normalize(v), _normalize(cent)) >= target - band);
}

/// 增量指派结果。
class AssignResult {
  const AssignResult({required this.photoId, required this.clusterIdx, required this.dist, required this.createdNew});

  final String photoId;

  /// -1 = 新建簇（调用方落库时用新 id）。
  final int clusterIdx;
  final double dist;
  final bool createdNew;
}

/// B7 增量指派（对已落库质心）：取现存簇质心比对，cos≥T 并入
/// （质心滑动），否则标记新建。纯函数；质心更新返回给调用方持久化。
///
/// 会话内二次机会（S1b，2026-09-28，仅 c 实拍域传入；全量路径同构见
/// domain_cluster.centroidCluster）：主判 best≥T 之外，若 best≥sessionThreshold
/// 且本照片的拍摄会话 ∈ 最近质心簇的会话集，并入该簇——修"同一拍摄会话
/// 内视觉差异大（cos 0.4~0.8）被拆散"（bug 家族）。会话 id 由调用方按
/// 拍摄时间链（gap≤30min）统一计算；本函数只做集合判定并同步维护
/// [centroidSessionIds]（并入加 id / 新建簇加单元素集），不落库——
/// 会话集随成员关系每轮从成员重建，无持久化状态。
/// 不传会话参数时行为与旧版逐位一致。
List<AssignResult> assignIncremental({
  required List<String> photoIds,
  required List<Float32List> vectors,
  required List<Float32List> centroids,
  required List<int> centroidSizes,
  double threshold = 0.45,
  List<int?>? photoSessionIds,
  List<Set<int>>? centroidSessionIds,
  double? sessionThreshold,
}) {
  assert(photoIds.length == vectors.length);
  assert(centroids.length == centroidSizes.length);
  assert(photoSessionIds == null || photoSessionIds.length == photoIds.length);
  assert(centroidSessionIds == null ||
      centroidSessionIds.length == centroids.length);
  final cents = [
    for (final c in centroids) Float32List.fromList(_normalize(c)),
  ];
  final sizes = [...centroidSizes];
  final out = <AssignResult>[];
  for (var i = 0; i < photoIds.length; i++) {
    final v = _normalize(vectors[i]);
    var best = -1.0;
    var bi = -1;
    for (var ci = 0; ci < cents.length; ci++) {
      final s = _dot(v, cents[ci]);
      if (s > best) {
        best = s;
        bi = ci;
      }
    }
    final sid = photoSessionIds?[i];
    var join = bi >= 0 && best >= threshold;
    if (!join &&
        bi >= 0 &&
        sessionThreshold != null &&
        sid != null &&
        centroidSessionIds != null &&
        best >= sessionThreshold &&
        centroidSessionIds[bi].contains(sid)) {
      join = true;
    }
    if (join) {
      // 【关键】滑动前快照旧质心（用于计算变化幅度）
      final oldCent = Float32List.fromList(cents[bi]);

      final n = sizes[bi] + 1;
      final c = cents[bi];
      for (var k = 0; k < c.length; k++) {
        c[k] = c[k] * ((n - 1) / n) + v[k] * (1.0 / n);
      }
      sizes[bi] = n;
      if (sid != null && centroidSessionIds != null) {
        centroidSessionIds[bi].add(sid);
      }

      // P1-11：质心滑动后检查变化幅度，>0.01 则重算刚并入成员的 dist
      // ponytail: 0.99 阈值无 benchmark，预期小簇(n≤10)触发、大簇(n>50)基本不触发；若发现大簇 dist 漂移再动态化
      final centroidChanged = _dot(oldCent, cents[bi]) < 0.99;
      final dist = centroidChanged ? _dot(v, cents[bi]) : best;

      out.add(AssignResult(
        photoId: photoIds[i],
        clusterIdx: bi,
        dist: dist,
        createdNew: false,
      ));
    } else {
      // 新簇：质心即该向量，占用下一个 idx。
      cents.add(Float32List.fromList(v));
      sizes.add(1);
      final ni = cents.length - 1;
      if (centroidSessionIds != null) {
        centroidSessionIds.add({?sid});
      }
      out.add(AssignResult(photoId: photoIds[i], clusterIdx: ni, dist: 1.0, createdNew: true));
    }
  }
  return out;
}

/// 逐簇嵌入指纹真值源（v33，R6）：d 域走文本模型常量，其余走视觉模型常量，
/// 加源 cid 首字符域前缀与该成员向量实际长度；无向量成员留空串（ABSENCE）。
String _computedEmbeddingFp(String cid, Float32List? vec) {
  if (vec == null || vec.isEmpty) return '';
  final prefix = cid[0];
  final model = prefix == 'd' ? AppConfig.textEmbModel : AppConfig.embeddingModel;
  return '$model|$prefix|${vec.length}';
}

/// 优先复用源簇已写实指纹（含跨写点逐字透传）；缺席时按 R6 现算。
String _sourceEmbeddingFp(AppDatabase db, String cid, Float32List? vec) {
  final stored = db.clusterDao.loadFingerprints()[cid];
  if (stored != null && stored.isNotEmpty) return stored;
  return _computedEmbeddingFp(cid, vec);
}

Float32List _normalize(Float32List v) {
  testNormalizeCount++; // T3 性能测试钩子
  var n = 0.0;
  for (var i = 0; i < v.length; i++) {
    n += v[i] * v[i];
  }
  n = math.sqrt(n);
  final o = Float32List(v.length);
  if (n == 0) return o;
  for (var i = 0; i < v.length; i++) {
    o[i] = v[i] / n;
  }
  return o;
}

double _dot(Float32List a, Float32List b) {
  testDotCount++; // T3 性能测试钩子
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

/// 移出单张照片到新单张簇（T2，2026-11-03）。
///
/// 实现：调用 ClusterDao.reassignPhoto 改派到新单张簇（schema 铁律：
/// photo_cluster.photo_id 是主键，每照片恒属一簇）+ 源簇质心重算 + 代表重选。
///
/// 返回：旧簇 id（用于 UI 刷新）；若照片无簇或已是单张簇，返回 null。
String? movePhotoToNewSingleton({
  required String photoId,
  required AppDatabase db,
}) {
  // 1. 查现簇
  final oldCid = db.clusterDao.clusterOf(photoId);
  if (oldCid == null) return null;

  // 2. 检查是否已是单张簇（size=1）
  final rows = db.db.select(
      'SELECT size, rep_photo_id FROM cluster WHERE cluster_id = ?',
      [oldCid]);
  if (rows.isEmpty) return null;
  final oldSize = rows.first['size'] as int;
  final oldRep = rows.first['rep_photo_id'] as String?;

  if (oldSize == 1) return null; // 单张簇无需移出

  // 3. 创建新单张簇 id
  final newCid = 'move_${DateTime.now().millisecondsSinceEpoch}_$photoId';

  // 4. 写入新簇行（单张，质心即该照片向量，rep=该照片）
  final vec = db.visualVec.get(photoId) ?? db.ocrFullVec.load(photoId);
  if (vec == null) {
    throw StateError('Photo $photoId has no vector, cannot create singleton cluster');
  }

  final now = DateTime.now().millisecondsSinceEpoch;

  // 事务保护：INSERT 新簇 + reassignPhotoTx + 质心/代表重算（失败回滚）。
  // #204（2026-11-13）：质心/代表更新原本在 COMMIT 之后——进程死在窗口
  // 会留下「成员已换、质心/代表仍旧」的半修复态，现整体移入事务；
  // 剩余成员按活成员口径取（#208，见 _liveMembers）。
  db.db.execute('BEGIN');
  try {
    // 指纹（v33）：优先源簇已写实值；缺席时按照片侧模型常量+源 cid 域前缀+
    // 实际向量长度现算，空串只留给无向量成员（T7 ABSENCE 门下轮回填）。
    final embedFp = _sourceEmbeddingFp(db, oldCid, vec);

    // 写入新单张簇行
    db.db.execute(
        'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, embed_fp) '
        'VALUES (?, NULL, 1, ?, 0, ?, ?, ?)',
        [newCid, vec.buffer.asUint8List(vec.offsetInBytes, vec.lengthInBytes), now, photoId, embedFp]);

    // 改派（调用原始方法避免嵌套事务，需传 oldCid）
    db.clusterDao.reassignPhotoTx(photoId, newCid, oldCid);

    // 源簇质心重算（若还有活成员；reassign 之后在事务内取，读即所见）
    final remainingMembers = _liveMembers(db, oldCid);
    if (remainingMembers.isNotEmpty) {
      // (id, vec) 对齐对（#90，2026-11-13）：无向量成员本就不可当代表，
      // 质心与代表重选共用同一份对齐列表——直接拿全成员列表配短向量表
      // 会在 pickRep 的按位索引处 RangeError（memberIds 超出 vectors）。
      final vecIds = <String>[];
      final vectors = <Float32List>[];
      for (final pid in remainingMembers) {
        final v = db.visualVec.get(pid) ?? db.ocrFullVec.load(pid);
        if (v != null) {
          vecIds.add(pid);
          vectors.add(v);
        }
      }

      if (vecIds.isNotEmpty) {
        // 计算新质心（归一化向量的平均）
        final newCent = Float32List(vectors[0].length);
        for (final v in vectors) {
          final nv = _normalize(v);
          for (var i = 0; i < newCent.length; i++) {
            newCent[i] += nv[i];
          }
        }
        for (var i = 0; i < newCent.length; i++) {
          newCent[i] /= vectors.length;
        }

        db.db.execute(
            'UPDATE cluster SET centroid = ? WHERE cluster_id = ?',
            [newCent.buffer.asUint8List(newCent.offsetInBytes, newCent.lengthInBytes), oldCid]);

        // 代表重选（若移出的是代表）
        if (oldRep == photoId) {
          final thumbPaths = <String, String>{};
          for (final pid in remainingMembers) {
            final tp = db.photoMeta.findById(pid)?.thumbPath;
            if (tp != null) thumbPaths[pid] = tp;
          }

          final newRep = pickRep(
            memberIds: vecIds,
            vectors: vectors,
            centroid: newCent,
            thumbPaths: thumbPaths,
          );

          if (newRep != null) {
            db.db.execute(
                'UPDATE cluster SET rep_photo_id = ? WHERE cluster_id = ?',
                [newRep, oldCid]);
          }
        }
      }
    }

    db.db.execute('COMMIT');
  } catch (_) {
    db.db.execute('ROLLBACK');
    rethrow;
  }

  return oldCid;
}

/// 活成员（#208，2026-11-13）：clusterDao.memberIds 是全行口径（含软删），
/// 质心/代表重选只该吃存活照片——与 cluster_dao._recalcSizes 的
/// deleted=0 口径对齐。dissolve 改派仍走全行 memberIds（软删行的
/// photo_cluster 指针也必须改派，防簇行删除后幽灵指向，#47 同款）。
List<String> _liveMembers(AppDatabase db, String cid) => [
      for (final r in db.db.select(
          'SELECT pc.photo_id FROM photo_cluster pc '
          'JOIN photo_meta pm ON pm.id = pc.photo_id '
          'WHERE pc.cluster_id = ? AND pm.deleted = 0 '
          'ORDER BY pc.dist DESC', [cid]))
        r['photo_id'] as String,
    ];

/// 重算簇质心（T30，2026-11-08，自 member_grid_sheet 批量移动流下沉）。
///
/// 数学与 [movePhotoToNewSingleton] 源簇重算同式：成员向量逐个归一化
/// 后平均；visual_vec 缺失回退 ocr_full_vec。簇无成员或成员全无向量
/// 时静默 no-op（原 sheet 侧语义）。
/// ponytail: 归一化内联不走 _normalize——_normalize 经 Float32List
/// 中转引入一次 f32 中间舍入，与原 sheet 内联双精度累加非逐位同
/// （T30 等价门实测 1-ULP 漂移）；逐位等价优先于代码复用。
void recomputeCentroid({
  required AppDatabase db,
  required String cid,
}) {
  // #208（2026-11-13）：活成员口径（memberIds 全行含软删，软删向量不得
  // 进质心）。
  final members = _liveMembers(db, cid);
  if (members.isEmpty) return;

  final vectors = <Float32List>[];
  for (final pid in members) {
    final v = db.visualVec.get(pid) ?? db.ocrFullVec.load(pid);
    if (v != null) vectors.add(v);
  }

  if (vectors.isEmpty) return;

  // #382（2026-11-13）：读算写包进事务（与 move/dissolve 的事务纪律
  // 一致）；UPDATE 本就单条原子，事务锁的是「读到写之间成员关系不变」。
  db.db.execute('BEGIN');
  try {
    // 计算新质心（原 sheet 内联序：sum-then-sqrt + 双精度累加）
    final newCent = Float32List(vectors[0].length);
    for (final v in vectors) {
      var n = 0.0;
      for (var i = 0; i < v.length; i++) {
        n += v[i] * v[i];
      }
      n = math.sqrt(n);
      if (n > 0) {
        for (var i = 0; i < v.length; i++) {
          newCent[i] += v[i] / n;
        }
      }
    }
    for (var i = 0; i < newCent.length; i++) {
      newCent[i] /= vectors.length;
    }

    db.db.execute(
        'UPDATE cluster SET centroid = ? WHERE cluster_id = ?',
        [newCent.buffer.asUint8List(newCent.offsetInBytes, newCent.lengthInBytes), cid]);

    db.db.execute('COMMIT');
  } catch (_) {
    db.db.execute('ROLLBACK');
    rethrow;
  }
}

/// 拆散簇（T4，2026-11-03）。
///
/// 每成员改派到新单张簇（无向量成员用零质心，#47）→ 删原簇行 → 触发事件索引重建。
/// schema 铁律：photo_cluster.photo_id 是主键，每照片恒属一簇 →
/// 成员数恒定，只有簇行消失。
///
/// 返回：成员数（用于确认文案）；簇不存在或已是单张簇返回 0。
int dissolveCluster({
  required String clusterId,
  required AppDatabase db,
}) {
  // 1. 查成员
  final members = db.clusterDao.memberIds(clusterId);
  if (members.isEmpty) return 0;

  // 2. 检查是否已是单张簇（size=1）——无需拆散
  final rows = db.db.select(
      'SELECT size FROM cluster WHERE cluster_id = ?', [clusterId]);
  if (rows.isEmpty) return 0;
  final size = rows.first['size'] as int;
  if (size == 1) return 0;

  // 3. 事务保护：逐成员改派到新单张簇，最后删除原簇
  db.db.execute('BEGIN');
  try {
    // 源簇已写实指纹则逐新簇透传；缺席时逐成员按域前缀+实际维数现算。
    final sourceFp = db.clusterDao.loadFingerprints()[clusterId] ?? '';
    for (final pid in members) {
      final vec = db.visualVec.get(pid) ?? db.ocrFullVec.load(pid);
      final embedFp = sourceFp.isNotEmpty
          ? sourceFp
          : _computedEmbeddingFp(clusterId, vec);
      // #47（2026-11-10 数据完整性批）：无向量成员也要改派——跳过会让
      // 其 photo_cluster 行继续指向被删除的本簇（幽灵指向，详情页/分类
      // 页读死簇）。零质心单张簇在增量指派中 _normalize 后 _dot 恒 0，
      // 不会吸附新照片；返回成员数也因此保持诚实（不再含被跳过者）。
      final cent = vec ?? Float32List(AppConfig.embeddingDim);

      final newCid = 'dissolve_${DateTime.now().millisecondsSinceEpoch}_$pid';
      final now = DateTime.now().millisecondsSinceEpoch;

      // 写新单张簇行
      db.db.execute(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, embed_fp) '
          'VALUES (?, NULL, 1, ?, 0, ?, ?, ?)',
          [newCid, cent.buffer.asUint8List(cent.offsetInBytes, cent.lengthInBytes), now, pid, embedFp]);

      // 改派（调用原始方法避免嵌套事务，需传 oldCid）
      final oldCid = db.clusterDao.clusterOf(pid);
      if (oldCid != null) {
        db.clusterDao.reassignPhotoTx(pid, newCid, oldCid);
      }
    }

    // 4. 删原簇行（成员已全部改派，photo_cluster 行数不变）
    db.db.execute('DELETE FROM cluster WHERE cluster_id = ?', [clusterId]);

    db.db.execute('COMMIT');
  } catch (e) {
    db.db.execute('ROLLBACK');
    rethrow;
  }

  return members.length;
}

/// NN-cos 质检门（DomainCluster 版，用于 recluster 路径）。
/// 输入：centroidCluster 的输出，输出：拆分后的簇列表。
/// 每个被剔成员生成新单张 DomainCluster（clusterId 由调用方重编）。
List<DomainCluster> pruneDriftedDomainClusters({
  required List<String> ids,
  required List<Float32List> vectors,
  required List<DomainCluster> clusters,
  required double gate,
  required int minSize,
}) {
  assert(ids.length == vectors.length);

  final out = <DomainCluster>[];

  // 2026-11-10 wave4 提速——idToIdx 每簇重建 O(簇×n) 提到循环外一次构建，行为零变化
  final idToIdx = <String, int>{};
  for (var i = 0; i < ids.length; i++) {
    idToIdx[ids[i]] = i;
  }

  for (final c in clusters) {
    if (c.members.length < minSize) {
      // 小簇不触碰
      out.add(c);
      continue;
    }

    // T3 性能优化：预归一化所有成员向量（避免循环内重复归一）
    // 预期：testNormalizeCount == members.length（每个向量归一化一次）
    final normalizedVectors = <String, Float32List>{};
    for (final pid in c.members) {
      final vi = idToIdx[pid]!;
      normalizedVectors[pid] = _normalize(vectors[vi]);
    }

    // 复制可变成员列表
    final mutableMembers = List<String>.from(c.members);
    final prunedMembers = <String>[];

    var changed = true;
    while (changed && mutableMembers.length >= minSize) {
      changed = false;

      // 计算每个成员的 NN-cos（使用预归一化向量）
      final nnCos = <double>[];
      for (final pid in mutableMembers) {
        final v = normalizedVectors[pid]!;
        var maxCos = 0.0;
        for (final qid in mutableMembers) {
          if (pid == qid) continue;
          final u = normalizedVectors[qid]!;
          final cos = _dot(v, u);
          if (cos > maxCos) maxCos = cos;
        }
        nnCos.add(maxCos);
      }

      // 找最弱成员
      final minNn = nnCos.reduce(math.min);
      if (minNn >= gate) {
        break;
      }

      // 找所有最弱者
      final weakestIndices = <int>[];
      for (var i = 0; i < nnCos.length; i++) {
        if ((nnCos[i] - minNn).abs() < 1e-10) {
          weakestIndices.add(i);
        }
      }

      // Tie-break: photoId compareTo 升序
      weakestIndices.sort((a, b) => mutableMembers[a].compareTo(mutableMembers[b]));

      final weakestIdx = weakestIndices.first;
      prunedMembers.add(mutableMembers[weakestIdx]);
      mutableMembers.removeAt(weakestIdx);
      changed = true;
    }

    // 剩余成员保持原簇
    if (mutableMembers.isNotEmpty) {
      out.add(DomainCluster(
        clusterId: c.clusterId,
        members: mutableMembers,
        centroid: c.centroid,
        repPhotoId: c.repPhotoId,
      ));
    }

    // 被剔成员 → 新单张簇（clusterId 由调用方重编，此处用占位符）
    // 使用预归一化向量，避免重复归一化
    for (final pid in prunedMembers) {
      out.add(DomainCluster(
        clusterId: '__pruned__',
        members: [pid],
        centroid: normalizedVectors[pid]!,
        repPhotoId: pid,
      ));
    }
  }

  return out;
}
