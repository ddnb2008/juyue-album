/// 聚类 DAO（S4c，schema v6）。
library;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

/// 全量重聚时 user 命名未落到任何新簇的审计事件（B3-T3）。
/// 只带长度/原因/域前缀，零真实簇名与照片内容；跨 isolate 可序列化。
class NameLossEvent {
  const NameLossEvent({
    required this.cid,
    required this.nameLength,
    required this.reason,
    required this.prefix,
  });

  /// 丢失名字的旧簇 id（合成夹具里仅示意，不承载真实簇名）。
  final String cid;
  /// 旧名字符数（不携带名字本身）。
  final int nameLength;
  /// 五值枚举：ambiguous-retention-tie / ambiguous-name-conflict /
  /// conflict-retention-loser（严格低留存冲突输家；曾有合格目标，仅因
  /// 另一个旧名以更高 retention 赢得同一目标才丢名，不能误报 no-eligible-target）/
  /// no-eligible-target / name-taken。
  final String reason;
  /// 旧 cid 首字符 d/s/c 域前缀。
  final String prefix;

  Map<String, Object?> toJson() => {
        'cid': cid,
        'nameLength': nameLength,
        'reason': reason,
        'prefix': prefix,
      };

  @override
  String toString() => 'NameLossEvent(${toJson()})';
}

class ClusterRow {
  const ClusterRow({
    required this.clusterId,
    this.name,
    required this.size,
    required this.named,
    this.embedFp = '',
  });

  final String clusterId;
  final String? name;
  final int size;
  final int named;
  /// 逐簇嵌入模型指纹（v33）；空串=旧行未知，首次全量重聚后写实。
  final String embedFp;
}

class ClusterDao {
  ClusterDao(this.db);

  final Database db;

  /// 只含存活照片的簇成员：命名输入与调试命名共用，软删照片不写回簇上下文。
  List<({String clusterId, String photoId})> liveClusterMembers() => [
        for (final r in db.select('SELECT pc.cluster_id, pc.photo_id '
            'FROM photo_cluster pc '
            'JOIN photo_meta pm ON pm.id = pc.photo_id '
            'WHERE pm.deleted = 0'))
          (clusterId: r['cluster_id'] as String, photoId: r['photo_id'] as String),
      ];

  void replaceAll(
      List<(ClusterRow, Float32List centroid, List<(String, double)> members)> clusters, {
      Map<String, String> reps = const {},
      List<NameLossEvent>? nameLossSink,
    }) {
    final t = DateTime.now().millisecondsSinceEpoch;
    db.execute('BEGIN');
    try {
      // 重聚不抹命名：簇名按成员重叠继承，不按 cluster_id——id 是位置序号
      // （cluster_controller.dart:170），重聚后同一组照片会换号，按 id 回填
      // 会把名字盖到无关照片组上。精确成员集匹配同样太脆：一张照片软删
      // /新增/从回收站恢复都会换键，用户起的名就永久丢了。改为保守的
      // Jaccard 最佳匹配：DELETE 前读每个已命名簇的成员集，新簇只继承
      // |old ∩ new| / |old ∪ new| ≥ 0.8 且最佳分唯一（并列 = 歧义）、
      // 严格压过次佳（次佳 < 0.6 或差值 ≥ 0.2）的旧名；
      // 歧义/弱重叠一律留空交命名服务重起，绝不猜名字，
      // 也不让「后写覆盖」静默丢掉输家的名字。
      // 空成员集两侧都不参与匹配；
      // 同一旧名至多被一个新簇认领（含自带名的新簇）；
      // 新簇自带名字优先且不被覆盖。
      //
      // 用户命名粘住（sticky inheritance，B3-T2）：用户手打的簇名必须
      // 扛住全量重聚——auto 名走严格 Jaccard，user 名走宽松 retention。
      // 为什么用 retention 不用 Jaccard：簇从 100 张涨到 130 张时
      // Jaccard=100/130=0.77 < 0.8 会丢名，但 retention=100/100=1.0 正确
      // 反映「用户的老照片全还在」的事实。retention 底线 0.5（旧成员过半
      // 仍聚在新簇里）；并列=歧义不挑（与既有同分规则一致）；冲突=两个
      // 旧 user 簇的最佳目标都是同一个新簇时，retention 高的赢、输家那
      // 轮直接丢名（绝不覆盖）。
      // ponytail: 只对已命名旧簇做 O(n·m) 扫描（数十量级），不建索引；
      // 若命名簇规模涨到千级再考虑倒排索引。
      // (活成员集, 名字, name_src, 旧簇 id)；cid 仅用于丢名审计事件。
      final oldNamed = <(Set<String> members, String name, String src, String cid)>[];
      for (final r in db.select(
          'SELECT cluster_id, name, name_src FROM cluster WHERE name IS NOT NULL')) {
        // #48 修复：成员集按活照片过滤（JOIN photo_meta.deleted=0），与
        // _recalcSizes / loadMembership 口径一致。软删照片不应参与命名继承
        // 的 Jaccard/retention 计算——它们已不在用户可见视图，计入会导致
        // 阈值判断失真（例如 100 张软删 30 张后 retention=0.7 误判为达标）。
        final ids = {
          for (final m in db.select(
              'SELECT pc.photo_id FROM photo_cluster pc '
              'JOIN photo_meta pm ON pm.id = pc.photo_id '
              'WHERE pc.cluster_id = ? AND pm.deleted = 0',
              [r['cluster_id'] as String]))
            m['photo_id'] as String,
        };
        if (ids.isEmpty) {
          // 修环 round 2（BLOCKER）：活成员全软删的命名簇也必须进审计——
          // 它不会进入 sticky/Jaccard 候选（空集两侧都不参与匹配），但旧行
          // 被 DELETE 后用户名确实消失，必须有恰好一条 no-eligible-target
          // 事件。空成员集沿用既有的「不参与继承匹配」语义，只作审计载体。
          oldNamed.add((ids, r['name'] as String,
              r['name_src'] as String? ?? 'auto', r['cluster_id'] as String));
          continue;
        }
        oldNamed.add((ids, r['name'] as String,
            r['name_src'] as String? ?? 'auto', r['cluster_id'] as String));
      }
      db.execute('DELETE FROM photo_cluster');
      db.execute('DELETE FROM cluster');
      final sc = db.prepare(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, name_src, embed_fp) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)');
      final sp = db.prepare(
          'INSERT OR REPLACE INTO photo_cluster(photo_id, cluster_id, dist) '
          'VALUES (?, ?, ?)');
      try {
        final usedNames = <String>{
          for (final (row, _, _) in clusters)
            if (row.name != null) row.name!,
        };
        // B3-T3: 丢名审计——逐旧簇 id 记账（同名 user 簇是多个独立持有人，
        // 不能因为某一条名字落位就把同名的所有旧簇都算保住：丢了谁的
        // user 名就必须为谁发一条事件）。claimsByName 只用于保留既有
        // 「按名字聚合认领」的 sticky 裁决语义；一旦胜出，只认领那个
        // 具体的 oldCid。status: pending / landed / 各失败原因。
        final lossStatus = List<String>.filled(oldNamed.length, 'pending');
        void markLoss(int i, String reason) {
          if (lossStatus[i] == 'pending' || lossStatus[i] == 'no-target') {
            lossStatus[i] = reason;
          }
        }
        void markLanded(int i) {
          lossStatus[i] = 'landed';
        }

        // --- sticky pass：user 命名旧簇按 retention 优先认领新簇 ---
        // retention = |old ∩ target| / |old|（旧成员在新簇的留存率，非 Jaccard）
        // 底线 0.5（旧成员过半仍聚在一起）；同 retention 并列=歧义不挑；
        // 两个 user 旧簇抢同一新簇=高 retention 赢、输家丢名。
        final carryByNewCluster = <String, String>{};
        final carrySrcByNewCluster = <String, String>{};
        final newClusterMembers = <String, Set<String>>{
          for (final (row, _, members) in clusters)
            if (row.name == null && members.isNotEmpty)
              row.clusterId: {for (final (pid, _) in members) pid},
        };
        // 按旧名分组：每个旧名找出所有 retention ≥ 0.5 的目标新簇
        // claims 带具体旧簇下标 i（不是名字）：同名多旧簇各自独立裁决，
        // 胜出只让那个 i landed；其余 i 仍可 Jaccard 兜底或发审计事件。
        final claimsByName = <String, List<(String targetCid, double retention, int i)>>{};
        for (var i = 0; i < oldNamed.length; i++) {
          final (oldMembers, oldName, oldSrc, _) = oldNamed[i];
          if (oldSrc != 'user') continue; // sticky 仅限 user 命名
          final targets = <(String, double, int)>[];
          for (final entry in newClusterMembers.entries) {
            final targetCid = entry.key;
            final target = entry.value;
            final overlap = oldMembers.intersection(target).length;
            final retention = overlap / oldMembers.length;
            if (retention >= 0.5) {
              targets.add((targetCid, retention, i));
            }
          }
          if (targets.isNotEmpty) {
            // 同名旧簇认领累积进同一桶（MD-b3residual-a）：整条覆写会让
            // 后插入的同名旧簇静默吞掉前者的认领集，下游「严格最高
            // retention 赢、并列全弃」就退化成按遍历序裁决；累积后胜者
            // 由 retention 决定而非插入序，与「绝不覆盖」教义对齐。
            claimsByName[oldName] ??= [];
            claimsByName[oldName]!.addAll(targets);
          } else {
            // retention < 0.5：Jaccard 兜底可能救回，先记 no-target 候选。
            lossStatus[i] = 'no-target';
          }
        }
        // 每个旧名：找最高 retention，严格唯一才认领；并列=歧义丢弃
        final claimsByTarget = <String, List<(String name, double retention, int i)>>{};
        for (final entry in claimsByName.entries) {
          final name = entry.key;
          final targets = entry.value;
          targets.sort((a, b) => b.$2.compareTo(a.$2));
          if (targets.length == 1) {
            (claimsByTarget[targets[0].$1] ??= []).add((name, targets[0].$2, targets[0].$3));
          } else if (targets[0].$2 > targets[1].$2) {
            // 严格最高
            (claimsByTarget[targets[0].$1] ??= []).add((name, targets[0].$2, targets[0].$3));
          }
          else {
            // 并列最高 retention=歧义：整条名字丢弃（既有行为）。
            // 注：同一持有人的次级目标已被上面「严格最高」分支认领，
            // 不会再留在这里争夺——所以本分支不保留次级目标，与历史行为一致。
            for (final target in targets.where((t) => t.$2 == targets[0].$2)) {
              markLoss(target.$3, 'ambiguous-retention-tie');
            }
          }
        }
        // 冲突解决：同一新簇被多个旧名认领时，高 retention 赢；并列则全丢弃
        for (final entry in claimsByTarget.entries) {
          final cid = entry.key;
          final cands = entry.value;
          cands.sort((a, b) => b.$2.compareTo(a.$2));
          final winners = cands.where((c) => c.$2 == cands[0].$2).toList();
          if (winners.length == 1) {
            final winner = winners.first;
            if (usedNames.add(winner.$1)) {
              carryByNewCluster[cid] = winner.$1;
              carrySrcByNewCluster[cid] = 'user';
              markLanded(winner.$3);
            } else {
              markLoss(winner.$3, 'name-taken');
            }
          } else {
            // 多旧名同 retention 抢同一新簇=歧义，全丢弃
            for (final cand in winners) {
              markLoss(cand.$3, 'ambiguous-name-conflict');
            }
          }
          // 严格低 retention 的输家：有合格目标（≥0.5），只因另一旧名
          // 赢同一目标才丢名——与「没有任何目标达标」的 no-eligible-target
          // 严格区分（T3 修环 reviewer MAJOR；见 NameLossEvent 注释）。
          for (final cand in cands) {
            if (cand.$2 == cands[0].$2) continue;
            markLoss(cand.$3, 'conflict-retention-loser');
          }
        }
        for (final (row, cent, members) in clusters) {
          final name = row.name;
          String? carry;
          String nameSrc = 'auto';
          if (name == null && members.isNotEmpty) {
            // sticky 认领优先
            carry = carryByNewCluster[row.clusterId];
            if (carry != null) {
              nameSrc = carrySrcByNewCluster[row.clusterId]!;
            } else {
              // 既有 Jaccard pass（行为字节不变，仅 oldNamed 元组多一字段）
              final target = {for (final (pid, _) in members) pid};
              var best = 0.0;
              var runnerUp = 0.0;
              String? bestName;
              // 名字与溯源同行：Jaccard 继承必须连同 name_src 一起带走，
              // 否则 user 名经此路落库会变 auto，后续丢名审计（只看
              // name_src='user'）收不到事件（终审 D2-F1）。
              var bestSrc = 'auto';
              var bestIndex = -1;
              var ambiguous = false;
              for (var i = 0; i < oldNamed.length; i++) {
                final (old, oldName, oldSrc, _) = oldNamed[i];
                final score = old.intersection(target).length /
                    old.union(target).length;
                if (score == best && score > 0) {
                  ambiguous = true; // 同分候选：绝不靠 SELECT 顺序挑一个
                } else if (score > best) {
                  runnerUp = best;
                  best = score;
                  bestName = oldName;
                  bestSrc = oldSrc;
                  bestIndex = i;
                  ambiguous = false;
                } else if (score > runnerUp) {
                  runnerUp = score;
                }
              }
              if (best >= 0.8 &&
                  !ambiguous &&
                  (runnerUp < 0.6 || best - runnerUp >= 0.2) &&
                  bestName != null &&
                  usedNames.add(bestName)) {
                carry = bestName;
                nameSrc = bestSrc;
                // Jaccard 继承在旧名同分时只选一个 bestName；逐旧簇落地，
                // 同名其他持有人仍按自身 sticky/Jaccard 结果审计。
                // 逐旧簇记真胜者下标：同名多持有人不得再按名字反取首个持有者。
                if (bestIndex >= 0) markLanded(bestIndex);
              }
            }
          }
          final finalName = name ?? carry;
          // 自带名的新簇 name_src 按调用方传入（row 无 src 字段，默认 auto）
          if (name != null) nameSrc = 'auto';
          sc.execute([
            row.clusterId,
            finalName,
            row.size,
            cent.buffer.asUint8List(cent.offsetInBytes, cent.lengthInBytes),
            finalName != null ? 1 : 0,
            t,
            reps[row.clusterId],
            nameSrc,
            row.embedFp,
          ]);
          for (final (pid, dist) in members) {
            sp.execute([pid, row.clusterId, dist]);
          }
        }
        // B3-T3: 每次 user 名丢失恰一条事件；auto 名不计。
        // Jaccard 成功保住的名字已在上面逐旧簇标 landed；这里只审计
        // 真正未落名的旧 user 簇。
        if (nameLossSink != null) {
          for (var i = 0; i < oldNamed.length; i++) {
            if (oldNamed[i].$3 != 'user') continue;
            final status = lossStatus[i];
            if (status == 'landed') continue;
            final reason = switch (status) {
              'ambiguous-retention-tie' => 'ambiguous-retention-tie',
              'ambiguous-name-conflict' => 'ambiguous-name-conflict',
              'conflict-retention-loser' => 'conflict-retention-loser',
              'name-taken' => 'name-taken',
              _ => 'no-eligible-target',
            };
            final cid = oldNamed[i].$4;
            nameLossSink.add(NameLossEvent(
              cid: cid,
              nameLength: oldNamed[i].$2.length,
              reason: reason,
              prefix: cid.isEmpty ? '' : cid[0],
            ));
          }
        }
      } finally {
        sc.close();
        sp.close();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  void setName(String clusterId, String name, {required String nameSrc}) {
    // #55：簇名空/纯空白是 release 可达的写（NamingService LLM JSON 名无校验），
    // assert 在 release 被裁——用运行时守卫统一拦在所有 setName 调用点之前。
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', '名称不能为空');
    }
    // debug 断言（MD-b3residual-a）：name_src 只收 auto/user 两态（非法值
    // 会污染 sticky 继承与人物/簇语义）；保持 debug-only 不改。
    assert(nameSrc == 'auto' || nameSrc == 'user',
        'nameSrc 只收 auto/user，收到: $nameSrc');
    db.execute(
        'UPDATE cluster SET name = ?, named = 1, name_src = ? WHERE cluster_id = ?',
        [name, nameSrc, clusterId]);
  }

  /// 簇合并（agent merge_clusters 写路下沉，A25/T17 + 批次二挂账①）。
  /// 成员重挂 + 源簇删除 + 目标 size 回填（按活成员计：JOIN photo_meta
  /// 滤软删，与 A9「size=活成员数」口径一致）。单事务；失败回滚后向上抛
  /// （调用方组中文回执）。
  void mergeClusters(String target, List<String> srcs) {
    // #52：assert 在 release 被裁，自删目标簇须用真实运行时守卫。
    if (srcs.contains(target)) {
      throw ArgumentError.value(target, 'srcs', 'target 不能在 srcs 中（会自删簇行）');
    }
    // 运行时存在性复查（非 assert）：target 已被删时 UPDATE 会把成员指到
    // 幽灵簇（孤儿行，分类页不可见）而 DELETE srcs 照常执行。
    if (db
        .select('SELECT 1 FROM cluster WHERE cluster_id = ? LIMIT 1', [target])
        .isEmpty) {
      throw StateError('目标簇 $target 不存在，无法合并');
    }
    final pp = List.filled(srcs.length, '?').join(', ');
    db.execute('BEGIN');
    try {
      db.execute(
          'UPDATE photo_cluster SET cluster_id = ? WHERE cluster_id IN ($pp)',
          [target, ...srcs]);
      db.execute('DELETE FROM cluster WHERE cluster_id IN ($pp)', srcs);
      _recalcSizes([target]);
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // ROLLBACK 自身异常不覆盖原始错误
      }
      rethrow;
    }
  }

  /// 簇当前名（Top4 整理提案卡用；无此簇返回 null）。
  String? nameOf(String clusterId) {
    final rows = db.select(
        'SELECT name FROM cluster WHERE cluster_id = ?', [clusterId]);
    return rows.isEmpty ? null : rows.first['name'] as String?;
  }

  /// 簇名来源（B3-5）：撤销改名要恢复原名是系统起名还是用户起名。
  /// 缺行/空值按 auto（旧数据与迁移期行兼容）。
  String nameSrcOf(String clusterId) {
    final rows = db.select(
        'SELECT name_src FROM cluster WHERE cluster_id = ?', [clusterId]);
    if (rows.isEmpty) return 'auto';
    final src = rows.first['name_src'] as String?;
    return (src == null || src.isEmpty) ? 'auto' : src;
  }

  /// 单图所属簇 id（无簇返回 null）。详情页入口用。
  String? clusterOf(String photoId) {
    final rows = db.select(
        'SELECT cluster_id FROM photo_cluster WHERE photo_id = ? LIMIT 1',
        [photoId]);
    return rows.isEmpty ? null : rows.first['cluster_id'] as String;
  }

  /// 单图换簇（move_photo 写路）。更新 photo_cluster 一行指针，返回旧簇 id
  ///（无簇返回 null）。若 photo_id 不存在静默无操作。
  /// 注意：不维护 cluster.named 字段（簇命名状态独立于成员变动）。
  /// 单事务保护；失败回滚后向上抛。
  String? reassignPhoto(String photoId, String targetClusterId) {
    // 先查旧簇
    final old = db.select(
        'SELECT cluster_id FROM photo_cluster WHERE photo_id = ?', [photoId]);
    if (old.isEmpty) return null;
    final oldCid = old.first['cluster_id'] as String;
    if (oldCid == targetClusterId) return oldCid; // 无变化

    db.execute('BEGIN');
    try {
      reassignPhotoTx(photoId, targetClusterId, oldCid);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    return oldCid;
  }

  /// 内部事务语句序列：更新 photo_cluster 一行指针并重算两簇 size。
  /// **勿单独调用**；入口是 reassignPhoto（带事务包装）。本方法为跨 library
  /// 调用公开（dissolveCluster 避免嵌套事务）。
  void reassignPhotoTx(String photoId, String targetClusterId, String oldCid) {
    db.execute(
        'UPDATE photo_cluster SET cluster_id = ? WHERE photo_id = ?',
        [targetClusterId, photoId]);
    // 两簇 size 字段重算（活成员口径）
    _recalcSizes([oldCid, targetClusterId]);
    // 源簇 rep 维护（#66）：被移走的是 rep 时立即改指，防悬空。
    _repairRepsAfterMove([oldCid]);
  }

  /// 批量移动照片到目标簇（T8 N+1 修复）。单事务批量更新，
  /// 避免循环调用 reassignPhoto 的多次事务开销。
  ///
  /// #122 修复：photoIds 按 500 分块（sqlite 绑定变量上限 999，每条 UPDATE
  /// 含 N 个占位符），防止大批量输入超出限制导致整事务回滚。所有块在同一
  /// 事务内执行，失败全回滚——原子性保证。
  void reassignPhotoBatch(Iterable<String> photoIds, String targetClusterId) {
    if (photoIds.isEmpty) return;
    final idList = photoIds.toList();
    const chunkSize = 500;

    // 查询所有旧簇 ID（一次性，不分块——SELECT 仅 1 个占位符 per id，
    // 999 上限内可容纳 999 个 id；超过 999 时分块查）。
    final oldCids = <String>{};
    for (var i = 0; i < idList.length; i += chunkSize) {
      final chunk = idList.sublist(i,
          (i + chunkSize > idList.length) ? idList.length : i + chunkSize);
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final rows = db.select(
          'SELECT DISTINCT cluster_id FROM photo_cluster WHERE photo_id IN ($placeholders)',
          chunk);
      for (final r in rows) {
        oldCids.add(r['cluster_id'] as String);
      }
    }

    db.execute('BEGIN');
    try {
      // 分块批量更新 photo_cluster（语句构造见 reassignPhotoStatements）
      for (final (sql, args) in reassignPhotoStatements(idList, targetClusterId)) {
        db.execute(sql, args);
      }

      // 重算所有受影响簇的 size（旧簇 + 新簇）
      _recalcSizes({...oldCids, targetClusterId});
      // 各源簇 rep 维护（#66，member_grid_sheet 批量移动路径）。
      _repairRepsAfterMove(oldCids);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 把换簇批量 UPDATE 拆成 ≤500 绑定的 IN 语句（#122；分片机制同
  /// photo_meta_dao.markAbsentStatements）。@visibleForTesting 供测试直接
  /// 锁语句形状，避免只在高变量上限 SQLite 上碰巧通过。
  @visibleForTesting
  static List<(String, List<Object?>)> reassignPhotoStatements(
      List<String> photoIds, String targetClusterId) {
    const chunkSize = 500;
    final out = <(String, List<Object?>)>[];
    for (var i = 0; i < photoIds.length; i += chunkSize) {
      final end = (i + chunkSize > photoIds.length)
          ? photoIds.length
          : i + chunkSize;
      final chunk = photoIds.sublist(i, end);
      final placeholders = List.filled(chunk.length, '?').join(', ');
      out.add((
        'UPDATE photo_cluster SET cluster_id = ? WHERE photo_id IN ($placeholders)',
        [targetClusterId, ...chunk],
      ));
    }
    return out;
  }

  /// 受影响簇 size 重算（活成员口径：JOIN photo_meta 滤软删，与 A9 一致）。
  /// 本类私有——仅供 mergeClusters / reassignPhotoTx / reassignPhotoBatch
  /// 三处逐字节同构 UPDATE 收敛（结构收敛批 T3，R5 口径）。注意
  /// photo_meta_dao._recountClusterSizes 的关联聚合单条形态是 7aa2005
  /// 刻意优化（photo_cluster.cluster_id 无索引），勿反向归一到本 helper。
  void _recalcSizes(Iterable<String> cids) {
    for (final cid in cids) {
      db.execute(
          'UPDATE cluster SET size = '
          '(SELECT COUNT(*) FROM photo_cluster pc '
          'JOIN photo_meta pm ON pm.id = pc.photo_id '
          'WHERE pc.cluster_id = ? AND pm.deleted = 0) '
          'WHERE cluster_id = ?',
          [cid, cid]);
    }
  }

  /// 换簇后 rep 维护（2026-11-10 数据完整性批 #66）：簇 rep_photo_id 若
  /// 指向已不在本簇的照片（被移走），立即改指 dist 降序首位活成员——
  /// 与 repOf / loadRepMap 兜底口径一致；无活成员则置 NULL（读侧 repOf
  /// 返回 null）。悬空 rep 的下游：事件分类 repTag、VLM 代表 preferredId、
  /// 增量 rep 选择、分类页 loadRepMap，全部会读到非成员照片。
  /// 目标簇只增不减成员，rep 不会因换入悬空，无需处理。
  void _repairRepsAfterMove(Iterable<String> cids) {
    for (final cid in cids) {
      final rows = db.select(
          'SELECT rep_photo_id FROM cluster WHERE cluster_id = ?', [cid]);
      if (rows.isEmpty) continue;
      final rep = rows.first['rep_photo_id'] as String?;
      if (rep == null) continue;
      final still = db.select(
          'SELECT 1 FROM photo_cluster WHERE photo_id = ? AND cluster_id = ? '
          'LIMIT 1', [rep, cid]);
      if (still.isNotEmpty) continue;
      final next = db.select(
          'SELECT pc.photo_id FROM photo_cluster pc '
          'JOIN photo_meta pm ON pm.id = pc.photo_id '
          'WHERE pc.cluster_id = ? AND pm.deleted = 0 '
          'ORDER BY pc.dist DESC LIMIT 1', [cid]);
      db.execute(
          'UPDATE cluster SET rep_photo_id = ? WHERE cluster_id = ?',
          [next.isEmpty ? null : next.first['photo_id'] as String, cid]);
    }
  }

  /// 活成员计数（agent 回执口径：软删照片不计，批次二挂账①）。
  int liveMemberCount(String clusterId) => db.select(
          'SELECT COUNT(*) c FROM photo_cluster pc '
          'JOIN photo_meta pm ON pm.id = pc.photo_id '
          'WHERE pc.cluster_id = ? AND pm.deleted = 0',
          [clusterId])
      .first['c'] as int;

  List<ClusterRow> listAll() => db
      .select('SELECT cluster_id, name, size, named FROM cluster '
          'ORDER BY size DESC')
      .map((r) => ClusterRow(
            clusterId: r['cluster_id'] as String,
            name: r['name'] as String?,
            size: r['size'] as int,
            named: (r['named'] as int?) ?? 0,
          ))
      .toList();

  List<String> memberIds(String clusterId) => [
        for (final r in db.select(
            'SELECT photo_id FROM photo_cluster WHERE cluster_id = ? '
            'ORDER BY dist DESC', [clusterId]))
          r['photo_id'] as String,
      ];

  int count() =>
      db.select('SELECT COUNT(*) c FROM cluster').first['c'] as int;

  /// 逐簇嵌入模型指纹（v33）。**返回全量 map，空串行原样保留**——
  /// 空串=ABSENCE 哨兵，T7 needsFingerprintBackfill 依赖它发现缺席；
  /// 过滤空串会让该谓词永远 false（R2-F2 契约，禁止破坏）。
  Map<String, String> loadFingerprints() => {
        for (final r in db.select('SELECT cluster_id, embed_fp FROM cluster'))
          r['cluster_id'] as String: r['embed_fp'] as String? ?? '',
      };

  // ---- 检索链 v3（簇折叠查询侧）----

  /// 簇代表图；NULL 兜底 = memberIds.first（dist 降序首位 = 质心最近
  /// 成员，与 P0 build_cluster_reps 主判据等价）。v11 前旧数据/未选代表
  /// 的簇走此路径。空簇返回 null。
  String? repOf(String clusterId) {
    final r = db.select(
        'SELECT rep_photo_id FROM cluster WHERE cluster_id = ?', [clusterId]);
    if (r.isEmpty) return null;
    final rep = r.first['rep_photo_id'] as String?;
    if (rep != null) return rep;
    final m = memberIds(clusterId);
    return m.isEmpty ? null : m.first;
  }

  /// 全库簇代表映射（clusterId → rep；NULL 同 repOf 兜底）。
  /// 空表返回空 Map（调用方全按单图单元处理）。
  Map<String, String> loadRepMap() {
    final out = <String, String>{};
    final rows = db.select(
        'SELECT c.cluster_id, c.rep_photo_id, '
        '(SELECT photo_id FROM photo_cluster p WHERE p.cluster_id = c.cluster_id '
        ' ORDER BY p.dist DESC LIMIT 1) AS fallback_rep '
        'FROM cluster c');
    for (final r in rows) {
      final rep = (r['rep_photo_id'] as String?) ?? r['fallback_rep'] as String?;
      if (rep != null) out[r['cluster_id'] as String] = rep;
    }
    return out;
  }

  /// photo_id → cluster_id（活照片；A9 读侧过滤：软删照片不出现在
  /// 成员表，恢复后自动回来——photo_cluster 行本身永久保留）。
  Map<String, String> loadMembership() => {
        for (final r in db.select(
            'SELECT pc.photo_id, pc.cluster_id FROM photo_cluster pc '
            'JOIN photo_meta pm ON pm.id = pc.photo_id '
            'WHERE pm.deleted = 0'))
          r['photo_id'] as String: r['cluster_id'] as String,
      };

  /// B7 增量：全量质心载入（cluster_id, centroid, size）。
  /// 质心按域混维（d=文本1024，s/c=视觉1152），按字节长推维度解码；长度非法才报错。
  List<(String, Float32List, int)> loadCentroids() {
    final rows = db.select('SELECT cluster_id, centroid, size FROM cluster');
    return [
      for (final r in rows)
        (
          r['cluster_id'] as String,
          _decodeAuto(r['centroid'] as Uint8List),
          r['size'] as int,
        ),
    ];
  }

  /// B7 增量：并入既有簇（质心+size 更新+成员挂接+rep 维护）或新建簇。
  /// [repUpdates] = 增量路径维护的簇代表（并入后按新质心重选，超
  /// repTieBand 才换人；带内保持原 rep，稳定性优先）。新建簇 rep=首成员
  /// （质心最近者，与全量口径一致——增量新建簇通常成员少，质心即均值）。
  void applyIncremental(
      List<(String clusterId, Float32List centroid, int size, List<(String pid, double dist)> joined)> updates,
      List<(String clusterId, Float32List centroid, List<(String pid, double dist)> members)> creates,
      {Map<String, String> repUpdates = const {},
      // B3-T3: 新建簇的指纹由调用方按 prefix 真值源计算；updates 不重写指纹。
      Map<String, String> embedFps = const {}}) {
    // #27 守卫：updates 与 creates 的 clusterId 不得相交
    final updateCids = {for (final u in updates) u.$1};
    final createCids = {for (final c in creates) c.$1};
    assert(updateCids.intersection(createCids).isEmpty,
        'updates 与 creates 的 clusterId 不得相交（会导致 PK 冲突）');
    db.execute('BEGIN');
    try {
      final su = db.prepare(
          'UPDATE cluster SET centroid = ?, size = ? WHERE cluster_id = ?');
      final suRep = db.prepare(
          'UPDATE cluster SET rep_photo_id = ? WHERE cluster_id = ?');
      final sc = db.prepare(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, rep_photo_id, embed_fp) '
          'VALUES (?, NULL, ?, ?, 0, ?, ?, ?)');
      final sp = db.prepare(
          'INSERT OR REPLACE INTO photo_cluster(photo_id, cluster_id, dist) VALUES (?, ?, ?)');
      try {
        for (final (cid, cent, size, joined) in updates) {
          su.execute([
            cent.buffer.asUint8List(cent.offsetInBytes, cent.lengthInBytes),
            size,
            cid,
          ]);
          final rep = repUpdates[cid];
          if (rep != null) suRep.execute([rep, cid]);
          for (final (pid, dist) in joined) {
            sp.execute([pid, cid, dist]);
          }
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final (cid, cent, members) in creates) {
          sc.execute([
            cid,
            members.length,
            cent.buffer.asUint8List(cent.offsetInBytes, cent.lengthInBytes),
            now,
            members.first.$1,
            embedFps[cid] ?? '',
          ]);
          for (final (pid, dist) in members) {
            sp.execute([pid, cid, dist]);
          }
        }
      } finally {
        su.close();
        suRep.close();
        sc.close();
        sp.close();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 按字节长自动推维度（质心混维：d 域文本 1024、s/c 域视觉 1152）。
  static Float32List _decodeAuto(Uint8List b) {
    if (b.length % 4 != 0 || b.isEmpty) {
      throw StateError(
          'centroid blob corrupt: ${b.length} bytes (not a positive multiple of 4)');
    }
    final dim = b.length ~/ 4;
    return Float32List.view(b.buffer, b.offsetInBytes, dim);
  }
}
