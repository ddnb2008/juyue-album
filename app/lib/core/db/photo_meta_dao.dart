import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../domain/photo_meta.dart';

/// 回收站视图行（deleted=1 且带时间戳；deleted=2 墓碑不显示）。
class DeletedPhoto {
  const DeletedPhoto({
    required this.id,
    required this.thumbPath,
    required this.fileName,
    required this.deletedAt,
  });

  final String id;
  final String? thumbPath;
  final String? fileName;
  final DateTime deletedAt;
}

/// photo_meta 表 DAO（S1）。
///
/// 映射约定：时间存 epoch 毫秒（UTC）；枚举（modality/time_source）存 name。
class PhotoMetaDao {
  PhotoMetaDao(this._db);

  final Database _db;

  /// 防御性兜底：deleted_reason 列的正身是 schema v32 迁移（app_database.dart 的 from < 32 分支）。
  /// 本懒建路径与正式迁移必须保持列形状及 deleted=2→user 回填语义一致，
  /// 双路收敛锁在 test/core/db/migration_v32_test.dart。若 DAO 被挂到
  /// 未经迁移的老库/测试库上，缺列时幂等补加并按用户隐藏
  /// 回填存量墓碑（宁可不自动复活，也不放回用户明确隐藏的照片）。
  void _ensureDeletedReasonColumn() {
    final cols = _db.select('PRAGMA table_info(photo_meta)');
    final exists = cols.any((r) => r['name'] == 'deleted_reason');
    if (!exists) {
      _db.execute('ALTER TABLE photo_meta ADD COLUMN deleted_reason TEXT');
      // 存量墓碑无法反推来源：统一按用户隐藏处理，宁可不自动复活，也绝不
      // 把用户明确隐藏的照片放回相册。新写入的 external 墓碑才可复活。
      _db.execute(
        'UPDATE photo_meta SET deleted_reason = ? WHERE deleted = 2',
        [deletedReasonUser],
      );
    }
  }

  static const String _cols =
      'id, path, dir_name, sha256, thumb_path, phash, dhash, exif_time, time_source, '
      'gps_lat, gps_lng, width, height, orientation, modality, vis_vec_id, '
      'txt_vec_id, deleted, created_at, file_name, media_source, text_dominant, '
      'carrier, carrier_conf, carrier_src, is_favorite, kind, duration_ms';

  /// 插入或按 id 覆盖（重扫同一资产）。created_at 保留首次入库时间，
  /// deleted 取 MAX（软删持久，重扫不复活，M6 spec §3.4）；恢复唯一
  /// 入口 [restore]（agent 确认卡「撤销」）。
  ///
  /// **deleted_at 同步**（#22 修复）：新行 deleted=1 时同步写 deleted_at=now，
  /// 否则 listDeleted() 的 `deleted_at IS NOT NULL` 过滤会漏掉这些行——它们
  /// 进了回收站但不可见、不可恢复、不可清理（幽灵软删）。ON CONFLICT 路径
  /// 不覆盖既有 deleted_at（回收站时间戳属于首次软删，重扫不得改写）。
  void upsert(PhotoMeta m) {
    final deletedAt = m.deleted
        ? (DateTime.now().millisecondsSinceEpoch)
        : null;
    _db.execute(
      'INSERT INTO photo_meta ($_cols, deleted_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET '
      // derive 字段（modality/media_source/text_dominant）与 carrier 三列
      // 不在 SET 中：derive 由 recomputeModalityAll 精修；carrier 判定一次
      // 永不重算（重扫不得覆盖，字段所有权同 derive 模式）——唯一写路径
      // updateCarrier/clearCarrier。新行走 VALUES 初判值。kind 属资产类型
      //（重扫可纠正——2026-10-26 视频误分类存量修复）。duration_ms 属视频属性
      //（重扫可纠正）。
      'path=excluded.path, dir_name=excluded.dir_name, sha256=excluded.sha256, '
      'thumb_path=excluded.thumb_path, phash=excluded.phash, dhash=excluded.dhash, '
      'exif_time=excluded.exif_time, time_source=excluded.time_source, '
      'gps_lat=excluded.gps_lat, gps_lng=excluded.gps_lng, '
      'width=excluded.width, height=excluded.height, '
      'orientation=excluded.orientation, '
      'vis_vec_id=excluded.vis_vec_id, txt_vec_id=excluded.txt_vec_id, '
      'deleted=MAX(photo_meta.deleted, excluded.deleted), '
      // #22：deleted_at 在 deleted 翻转 0→1 时同步写入（COALESCE 保留既有时间戳，
      // 防止重扫覆盖回收站入站时间）。
      'deleted_at=COALESCE(photo_meta.deleted_at, excluded.deleted_at), '
      'file_name=excluded.file_name, kind=excluded.kind, duration_ms=excluded.duration_ms',
      [
        m.id,
        m.path,
        m.dirName,
        m.sha256,
        m.thumbPath,
        m.phash,
        m.dhash,
        m.exifTime?.millisecondsSinceEpoch,
        m.timeSource.name,
        m.gpsLat,
        m.gpsLng,
        m.width,
        m.height,
        m.orientation,
        m.modality.name,
        m.visVecId,
        m.txtVecId,
        m.deleted ? 1 : 0,
        m.createdAt?.millisecondsSinceEpoch ??
            DateTime.now().millisecondsSinceEpoch,
        m.fileName,
        m.mediaSource.name,
        m.textDominant ? 1 : 0,
        m.carrier,
        m.carrierConf,
        m.carrierSrc,
        m.isFavorite ? 1 : 0,
        m.kind,
        m.durationMs,
        deletedAt,
      ],
    );
  }

  /// derive 字段唯一写路径（recomputeModalityAll 用）：upsert 的
  /// ON CONFLICT SET 不含 derive 字段（重扫不得覆盖精修值），管线
  /// 精修走本方法。
  void updateDerive({
    required String id,
    required MediaModality modality,
    required MediaSource mediaSource,
    required bool textDominant,
  }) {
    _db.execute(
      'UPDATE photo_meta SET modality = ?, media_source = ?, '
      'text_dominant = ? WHERE id = ?',
      [modality.name, mediaSource.name, textDominant ? 1 : 0, id],
    );
  }

  /// B5-1 文件名时间恢复专用写路径（upsert 的 ON CONFLICT 不更新
  /// 既有行的 time 字段——重扫保护，同 updateDerive 的理由）。
  /// 参数绑定与 `_db.execute` 照抄 updateDerive(:94)/updateCarrier(:109)
  /// 房内 idiom（交叉复审：禁字符串插值）。
  void updateRecoveredTime(String id, int exifTime) {
    _db.execute(
      'UPDATE photo_meta SET exif_time = ?, time_source = ? WHERE id = ?',
      [exifTime, TimeSource.fnTs.name, id],
    );
  }

  /// carrier 三列唯一写路径（carrier_service 判定落库用）。判定一次
  /// 永不重算：重扫 upsert 不覆盖，仅本方法与 clearCarrier 可写。
  void updateCarrier(String id,
      {required String carrier, required double conf, required String src}) {
    _db.execute(
      'UPDATE photo_meta SET carrier = ?, carrier_conf = ?, carrier_src = ? '
      'WHERE id = ?',
      [carrier, conf, src, id],
    );
  }

  /// 批量 carrier 写路径（载体分流阶段用，消除逐行 autocommit fsync）。
  /// 所有行在一个事务内 flush（BEGIN → N 条 UPDATE → COMMIT），失败回滚。
  /// 每 500 行一个事务——分块是性能选择（控制单事务 WAL 尺寸），非硬限制：
  /// sqlite 999 绑定变量上限是「每语句」不是「每事务」，此处每条 UPDATE 仅
  /// 4 参数，远未触顶。
  void updateCarrierBatch(
      List<({String id, String carrier, double conf, String src})> rows) {
    if (rows.isEmpty) return;
    const chunkSize = 500;
    for (var i = 0; i < rows.length; i += chunkSize) {
      final end =
          (i + chunkSize > rows.length) ? rows.length : i + chunkSize;
      final chunk = rows.sublist(i, end);
      _db.execute('BEGIN');
      try {
        for (final r in chunk) {
          _db.execute(
            'UPDATE photo_meta SET carrier = ?, carrier_conf = ?, '
            'carrier_src = ? WHERE id = ?',
            [r.carrier, r.conf, r.src, r.id],
          );
        }
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  /// 清判定（OCR 重跑 text 变化时随附重判——enrich ocr_meta upsert
  /// 成功处调用）。三列归 null，下轮 carrier 阶段重判。
  void clearCarrier(String id) {
    _db.execute(
      'UPDATE photo_meta SET carrier = NULL, carrier_conf = NULL, '
      'carrier_src = NULL WHERE id = ?',
      [id],
    );
  }

  /// 目录路由缓存全量载入（第 0.5 层，carrier_service 启动一次拉全表）。
  /// 值为 (route, conf, src)；route='' 表示 pass。
  Map<String, (String, double, String)> loadDirRoutes() => {
        for (final r in _db.select('SELECT dir_name, route, conf, src FROM dir_route'))
          r['dir_name'] as String: (
            r['route'] as String,
            r['conf'] as double,
            r['src'] as String,
          ),
      };

  /// 批量目录路由写路径（载体分流阶段用，消除逐行 autocommit fsync）。
  /// 所有行在一个事务内 flush（BEGIN → N 条 INSERT/UPDATE → COMMIT），失败回滚。
  /// 超过 500 行分多个事务（sqlite 绑定变量上限 999，每条 INSERT 4 参数）。
  void saveDirRouteBatch(
      List<({String dirName, String route, double conf, String src})> dirs) {
    if (dirs.isEmpty) return;
    const chunkSize = 500;
    for (var i = 0; i < dirs.length; i += chunkSize) {
      final end =
          (i + chunkSize > dirs.length) ? dirs.length : i + chunkSize;
      final chunk = dirs.sublist(i, end);
      _db.execute('BEGIN');
      try {
        for (final d in chunk) {
          _db.execute(
            'INSERT INTO dir_route (dir_name, route, conf, src) VALUES (?, ?, ?, ?) '
            'ON CONFLICT(dir_name) DO UPDATE SET '
            'route=excluded.route, conf=excluded.conf, src=excluded.src',
            [d.dirName, d.route, d.conf, d.src],
          );
        }
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  /// 目录路由落库（同名目录重判覆盖，upsert 语义）。pass 也落库防重查。
  /// 保存目录路由（INSERT OR REPLACE）。
  ///
  /// **语义**：last-write-wins，同名目录的后写覆盖前写。
  /// 无版本标记，调用方须自行协调并发写入（媒体扫描单线程，无需并发控制）。
  void saveDirRoute(
      {required String dirName,
      required String route,
      required double conf,
      required String src}) {
    _db.execute(
      'INSERT INTO dir_route (dir_name, route, conf, src) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(dir_name) DO UPDATE SET '
      'route=excluded.route, conf=excluded.conf, src=excluded.src',
      [dirName, route, conf, src],
    );
  }

  PhotoMeta? findById(String id) {
    final rows = _db.select('SELECT $_cols FROM photo_meta WHERE id = ?', [id]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// 活行点查（deleted=0）：流式 enrich 按主键现查用。
  /// 与 findById 不同——后者含软删行，38 个调用者（详情页/去重/搜索/
  /// 回收站）依赖该语义，勿改。
  PhotoMeta? findLiveById(String id) {
    final rows = _db.select(
      'SELECT $_cols FROM photo_meta WHERE id = ? AND deleted = 0', [id]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// 内容级查重：返回同 sha256 且未软删的既有行 id（无则 null）。
  /// 供预处理跳过重复计算（缩略图/pHash 可复用），注意 id 不返回。
  String? findIdBySha256(String sha256) {
    final rows = _db.select(
      'SELECT id FROM photo_meta WHERE sha256 = ? AND deleted = 0 LIMIT 1',
      [sha256],
    );
    return rows.isEmpty ? null : rows.first['id'] as String;
  }

  /// 在库且未软删行的缩略图路径点查（agent view_photos 注入用，T6：
  /// 取代 makeThumbLoader 的构造时全表快照——会话内增删即时可见）。
  String? thumbPathOfLive(String id) {
    final rows = _db.select(
        'SELECT thumb_path FROM photo_meta WHERE id = ? AND deleted = 0',
        [id]);
    return rows.isEmpty ? null : rows.first['thumb_path'] as String?;
  }

  /// 批量存在性点查（agent 工具按需校验 id 用，A14②/T18：替代
  /// listAll 全表构 set——organize/view 只在带 photo_ids 时才查）。
  // 分块大小 500：SQLite 旧版绑定变量上限 999，留余量防超界。
  static const int _idsChunkSize = 500;
  Set<String> existingIds(List<String> ids) {
    if (ids.isEmpty) return const {};
    final result = <String>{};
    for (var i = 0; i < ids.length; i += _idsChunkSize) {
      final end = (i + _idsChunkSize > ids.length) ? ids.length : i + _idsChunkSize;
      final chunk = ids.sublist(i, end);
      final pp = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
          'SELECT id FROM photo_meta WHERE id IN ($pp) AND deleted = 0', chunk);
      for (final r in rows) {
        result.add(r['id'] as String);
      }
    }
    return result;
  }

  /// 重扫指纹：仅 (asset.fileSize 字节数, MediaStore DATE_MODIFIED 秒)
  /// 二元组，NULL 列=未指纹化（永不命中）。唯一写路径：扫描页事务内调用，
  /// 不进 upsert/_cols（跳过路径没有 PhotoMeta 对象），参数绑定照
  /// updateDerive idiom（禁字符串插值）。
  void writeScanFingerprint(String id, int size, int mtimeSec) {
    _db.execute(
      'UPDATE photo_meta SET fp_size = ?, fp_mtime = ? WHERE id = ?',
      [size, mtimeSec, id],
    );
  }

  /// 批量读重扫指纹（schema v34），按 existingIds 的 500/块惯用形分片。
  /// 只取 deleted=0 的存活行；回收站/墓碑行不参与短路。
  ///
  /// 值形状：`({int? size, int? mtimeSec, String? thumbPath})`——thumbPath
  /// 随同一次 SELECT 带出，供 T2 的缩略图存在性守卫零额外查询使用。
  /// 缺列（未迁移老库）抛 SqliteException，绝不静默当全匹配。
  Map<String, ({int? size, int? mtimeSec, String? thumbPath})>
      loadScanFingerprints(Iterable<String> ids) {
    final result =
        <String, ({int? size, int? mtimeSec, String? thumbPath})>{};
    final all = ids.toList();
    for (var i = 0; i < all.length; i += _idsChunkSize) {
      final chunk = all.sublist(i, math.min(i + _idsChunkSize, all.length));
      if (chunk.isEmpty) break;
      final pp = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
        'SELECT id, fp_size, fp_mtime, thumb_path FROM photo_meta '
        'WHERE id IN ($pp) AND deleted = 0',
        chunk,
      );
      for (final r in rows) {
        result[r['id'] as String] = (
          size: r['fp_size'] as int?,
          mtimeSec: r['fp_mtime'] as int?,
          thumbPath: r['thumb_path'] as String?,
        );
      }
    }
    return result;
  }

  /// 三态分类：每个 id 归入 live（deleted=0）、deleted（deleted=1）、missing（无行）。
  /// A4（receipt-honesty）：软删照片不应与幻觉 id 混在同一「不存在」桶。
  /// 分块模式同 existingIds（500/块，防绑定变量超界）。
  ({Set<String> live, Set<String> deleted, Set<String> missing}) classifyIds(
      List<String> ids) {
    if (ids.isEmpty) {
      return (
        live: const <String>{},
        deleted: const <String>{},
        missing: const <String>{},
      );
    }
    final live = <String>{};
    final deleted = <String>{};
    for (var i = 0; i < ids.length; i += _idsChunkSize) {
      final end = (i + _idsChunkSize > ids.length) ? ids.length : i + _idsChunkSize;
      final chunk = ids.sublist(i, end);
      final pp = List.filled(chunk.length, '?').join(', ');
      final rows = _db.select(
          'SELECT id, deleted FROM photo_meta WHERE id IN ($pp)', chunk);
      for (final r in rows) {
        final id = r['id'] as String;
        final del = r['deleted'] as int;
        if (del == 0) {
          live.add(id);
        } else {
          deleted.add(id);
        }
      }
    }
    final seen = {...live, ...deleted};
    final missing = {for (final id in ids) if (!seen.contains(id)) id};
    return (live: live, deleted: deleted, missing: missing);
  }

  /// 墓碑来源（B#4）：external=系统相册文件消失（文件回归时可自动复活）；
  /// user=用户永久隐藏/回收站到期（绝不自动复活）；NULL=来源不明的历史
  /// 墓碑（保守不复活）。列由 schema v32 建，DAO 懒建只作防御性兜底。
  static const String deletedReasonExternal = 'external';
  static const String deletedReasonUser = 'user';

  /// 到期自动清理墓碑（B5 CRACK-m1purge）：purgeExpired 把回收站 30 天到期行
  /// 转 deleted=2 时写本 reason，与用户手动永久删除（user）、外部减量
  /// （external）区分——回收站页据此披露「自动清理 N 张」。
  /// 对复活链语义与 user 相同（revive/externallyMissingTombstonedIds 只认
  /// external，到期墓碑绝不自动复活）。改动前已清的旧行 reason='user'
  /// 不追溯，披露计数从本改动起算。
  static const String deletedReasonExpired = 'expired';

  /// 软删指定照片（M5 去重清理，UI 确认后调用）。返回受影响行数（T7）。
  /// 同事务回填受影响簇 size（A9 读侧方案：photo_cluster 行保留——
  /// 撤销回簇路径靠它；软删由读侧过滤，见 ClusterDao.loadMembership）。
  int markDeleted(List<String> ids) {
    _ensureDeletedReasonColumn();
    if (ids.isEmpty) return 0;
    final placeholders = List.filled(ids.length, '?').join(', ');
    return _setDeletedFlag(
      ids,
      'SET deleted = 1, deleted_at = ?, deleted_reason = NULL',
      'WHERE deleted = 0 AND id IN ($placeholders)',
      [DateTime.now().millisecondsSinceEpoch, ...ids],
    );
  }

  /// 外部缺席墓碑：标记本轮扫描中缺席的资产为 deleted=2（墓碑）。
  /// 缺席=外部文件已不存在，不进回收站（恢复会悬空），直接落墓碑。
  /// 同事务重算受影响簇 size/质心与人物 size/cover（N1 契约：deleted=0↔2
  /// 翻转改变活成员集，快照列不随查询自更新）。
  /// 返回受影响行数。
  int markAbsent(Set<String> presentIds) {
    _ensureDeletedReasonColumn();
    assert(presentIds.isNotEmpty, 'presentIds 不能为空（会误删全库）');
    if (presentIds.isEmpty) return 0;
    // 将被翻转的行（deleted=0 且不在本轮 seen）在 UPDATE 前捕获，
    // 供事务内簇 size/质心重算（N1）。随后按 affectedIds 分批 IN 更新：
    // 逐批 NOT IN (seen 子集) 会误杀在后续批次中出现的存活照片，故不能
    // 直接对原 NOT IN 占位符分片。
    final affectedIds = [
      for (final r in _db.select('SELECT id FROM photo_meta WHERE deleted = 0'))
        if (!presentIds.contains(r['id'] as String)) r['id'] as String,
    ];
    if (affectedIds.isEmpty) return 0;
    return _runDeletedFlagTransaction(
      affectedIds,
      markAbsentStatements(affectedIds, DateTime.now().millisecondsSinceEpoch),
    );
  }

  /// 把外部缺席翻转拆成 ≤500 绑定的 IN 语句；同 chunk 口径见
  /// existingIds/reassignPhotoBatch。测试直接锁每条语句绑定数，避免只在
  /// 高变量上限 SQLite 上碰巧通过。
  @visibleForTesting
  static List<(String, List<Object?>)> markAbsentStatements(
      List<String> affectedIds, int now) {
    final out = <(String, List<Object?>)>[];
    for (var i = 0; i < affectedIds.length; i += _idsChunkSize) {
      final end = (i + _idsChunkSize > affectedIds.length)
          ? affectedIds.length
          : i + _idsChunkSize;
      final chunk = affectedIds.sublist(i, end);
      final placeholders = List.filled(chunk.length, '?').join(', ');
      out.add((
        'UPDATE photo_meta SET deleted = 2, deleted_at = ?, deleted_reason = ? '
        'WHERE deleted = 0 AND id IN ($placeholders)',
        [now, deletedReasonExternal, ...chunk],
      ));
    }
    return out;
  }

  /// 恢复软删（显式操作唯一入口：agent 确认卡「撤销」，spec §3.4）。
  /// 语义收紧：只回 `deleted = 1`（`deleted = 2` 墓碑可复活 via revive()，同 MediaStore id 文件回归时），同时清 `deleted_at = NULL`。
  /// 返回受影响行数；同事务回填受影响簇 size（A9）。
  int restore(List<String> ids) {
    _ensureDeletedReasonColumn();
    if (ids.isEmpty) return 0;
    final placeholders = List.filled(ids.length, '?').join(', ');
    return _setDeletedFlag(
      ids,
      'SET deleted = 0, deleted_at = NULL, deleted_reason = NULL',
      'WHERE deleted = 1 AND id IN ($placeholders)',
      ids,
    );
  }

  /// 回收站列表（deleted=1 且带时间戳；deleted=2 墓碑不显示）。
  List<DeletedPhoto> listDeleted() => [
        for (final r in _db.select(
            'SELECT id, thumb_path, file_name, deleted_at FROM photo_meta '
            'WHERE deleted = 1 AND deleted_at IS NOT NULL '
            'ORDER BY deleted_at DESC'))
          DeletedPhoto(
            id: r['id'] as String,
            thumbPath: r['thumb_path'] as String?,
            fileName: r['file_name'] as String?,
            deletedAt: DateTime.fromMillisecondsSinceEpoch(
                r['deleted_at'] as int),
          ),
      ];

  /// 到期自动清理墓碑计数（回收站页披露行「自动清理 N 张」）。只数
  /// deleted_reason='expired'——hideForever 的 user 与 external 减量墓碑
  /// 不混入；改动前的旧清理行（reason='user'）如实不进计数。
  int countPurgedExpired() {
    _ensureDeletedReasonColumn();
    final rows = _db.select(
        'SELECT COUNT(*) AS n FROM photo_meta '
        'WHERE deleted = 2 AND deleted_reason = ?',
        [deletedReasonExpired]);
    return rows.first['n'] as int;
  }

  /// 永久移除（App 内隐藏）：deleted=2 墓碑。媒体文件与 DB 行永不删——
  /// 墓碑保留使增量 diff（allIds 含软删行）不复活不重灌。
  ///
  /// **cluster.size 语义**：仅计数 deleted=0 活成员。deleted=1 软删
  /// 照片已不在活成员视图（见 loadMembership），故本方法无需 recount。
  /// deleted=2 墓碑同被排除，cluster.size 仍为活成员精确计数。
  ///
  /// **person.size 语义**：基于 deleted=0 活脸——hideForever 1→2 不影响活脸集，无需 recount。
  int hideForever(List<String> ids) {
    _ensureDeletedReasonColumn();
    if (ids.isEmpty) return 0;
    final placeholders = List.filled(ids.length, '?').join(', ');
    _db.execute(
        'UPDATE photo_meta SET deleted = 2, deleted_at = NULL, '
        'deleted_reason = ? WHERE deleted = 1 '
        'AND id IN ($placeholders)',
        [deletedReasonUser, ...ids]);
    return _db.updatedRows;
  }

  /// 外部减量墓碑（D1）：用户在系统相册删图后，增量同步检测到 missing 集，
  /// 直接落 deleted=2 墓碑（不进回收站，因文件已不存在，恢复会悬空）。
  /// 同事务重算受影响簇 size/质心与人物 size/cover（N1 契约，见 markAbsent）。
  /// 返回受影响行数。
  int tombstoneMissing(Iterable<String> ids) {
    _ensureDeletedReasonColumn();
    if (ids.isEmpty) return 0;
    final idList = ids.toList();
    final placeholders = List.filled(idList.length, '?').join(', ');
    final now = DateTime.now().millisecondsSinceEpoch;
    return _setDeletedFlag(
      idList,
      'SET deleted = 2, deleted_at = ?, deleted_reason = ?',
      'WHERE deleted = 0 AND id IN ($placeholders)',
      [now, deletedReasonExternal, ...idList],
    );
  }

  /// 软删/恢复/墓碑/复活五路径共用壳（markDeleted/restore/markAbsent/
  /// tombstoneMissing/revive）：affected 捕获 + BEGIN/UPDATE/重算/COMMIT
  /// 单实现；SET/WHERE/参数由调用方拼。
  /// N1 契约：deleted=0↔1/0↔2 翻转都改变活成员集——事务内重算受影响簇
  /// size（计数快照）、质心（内容快照）与人物 size/cover，读侧
  /// （loadCentroids/assignIncremental）拿到的快照不再漂移。
  int _setDeletedFlag(List<String> ids, String setClause, String whereClause,
      List<Object?> params) =>
      _runDeletedFlagTransaction(
          ids, [('UPDATE photo_meta $setClause $whereClause', params)]);

  /// 软删/恢复/墓碑/复活共用的事务边界；markAbsent 传入已分片的 UPDATE，
  /// 其余路径传入单条语句。派生量在同一事务内只重算一次。
  int _runDeletedFlagTransaction(
      List<String> ids, List<(String, List<Object?>)> updates) {
    // 受影响簇在 UPDATE 前按分块捕获（500/块，防绑定变量超界）。
    final cidSet = <String>{
      for (var i = 0; i < ids.length; i += _idsChunkSize)
        ..._affectedClusters(ids.sublist(
            i,
            (i + _idsChunkSize > ids.length)
                ? ids.length
                : i + _idsChunkSize)),
    };
    final cids = cidSet.toList()..sort();
    _db.execute('BEGIN');
    try {
      var n = 0;
      for (final update in updates) {
        _db.execute(update.$1, update.$2);
        n += _db.updatedRows;
      }
      _recountClusterSizes(cids);
      _recomputeClusterCentroids(cids);
      _recountPersonSizesAndCovers();
      _db.execute('COMMIT');
      return n;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 照片 id 集所在的簇 id（去重）。
  List<String> _affectedClusters(List<String> ids) {
    final pp = List.filled(ids.length, '?').join(', ');
    return [
      for (final r in _db.select(
          'SELECT DISTINCT cluster_id FROM photo_cluster '
          'WHERE photo_id IN ($pp)', ids))
        r['cluster_id'] as String,
    ];
  }

  /// 30 天窗口到期清除（懒触发：DB 打开时）。返回转墓碑行数。
  ///
  /// **cluster.size 语义**：见 hideForever 注释。deleted=1→2
  /// 不改变活成员计数，无需 recount。
  ///
  /// 时钟跳变守卫（2026-11-10 T16/E27）：purgeExpired 把 deleted=1（回收站，
  /// 可恢复）永久转 deleted=2（墓碑，不可恢复）。它每次开库懒跑，判据是
  /// DateTime.now()-30d——设备时钟向前跳（离线多日/时区修正/模拟器滞后，
  /// 项目已记录 guest 时钟滞后一天）就等于把回收站里的照片一次性永久抹掉，
  /// 且用户毫不知情。
  ///
  /// 跨进程没有单调时钟可用，只能做「跳变守卫」：记下本库见过的最大时间戳
  /// （clock_guard 单行表，DAO 懒建——schema 迁移权在 app_database.dart，
  /// 本表无消费方、无查询，懒建合法 sqlite）。
  ///
  /// **前向钳制，永不冻结**（2026-11-10 复审裁决，取代首版「超前 >slack 即
  /// 跳过」——那会把「三天没开 App」这种普通场景永久停掉清理）：本轮清理
  /// 判据最多前进 slack=24h。真实长时间未开 App 时清理逐轮追上（每开一次
  /// 前进 ≤1 天）；伪前跳（改时钟/校准）单轮最多把判据多推 1 天，两头都
  /// 不会永久冻结。时钟**回退**仍整轮跳过（回退无害于清理，但强信号时钟
  /// 不可靠，保守方向=不删）且不改写 guard。守卫先于 UPDATE 写入：崩溃
  /// 不能丢标记。
  ///
  /// [nowMs] 可注入时钟（测试锁跳变行为用；生产缺省=真实墙钟）。
  static const int _purgeClockSlackMs = 24 * 60 * 60 * 1000; // 24h
  // slack=24h 的取舍：大于挂起/休眠类正常间隔（分钟~小时级），又远小于
  // 30 天清理窗（至多把清理推迟 24h，代价可忽略），两头都有宽裕余量。

  int purgeExpired({int Function()? nowMs}) {
    _ensureDeletedReasonColumn();
    final now = nowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;
    final guard = _readClockGuard();
    if (guard != null && now < guard) {
      debugPrint('[album-db] purgeExpired 跳过：时钟回退 now=$now last=$guard');
      return 0;
    }
    final effectiveNow =
        (guard == null || now - guard <= _purgeClockSlackMs)
            ? now
            : guard + _purgeClockSlackMs;
    // 恒写**钳制后**的判据（不是本轮墙钟读数）。
    //
    // 写原始墙钟会让钳制变成一次性的：跳变轮 guard 被推到跳变后的读数，
    // 下一轮 now-guard≈0 → 不再触发钳制 → 判据一次性推进全部跳变量，回收站
    // 被整批永久转 deleted=2（不进回收站、UI 无恢复入口）。而错钟持续两轮
    // 正是「改日期/校时」这类事故的常见形态，且模拟器 guest 时钟本就滞后。
    //
    // 写 effectiveNow 后：真实久未开 App 每轮前进 ≤1 天逐轮追上（回退分支
    // 只比 now<guard，不受影响）；伪前跳则每轮也只能多推 1 天，任何持续
    // 时长的跳变都不会把清理判据一次性推穿。
    //
    // #30/#35 修复：guard 写入与 UPDATE 包在同一事务内，防止崩溃导致
    // guard 已推进但清理未执行（或反之）的不一致状态。
    _db.execute('BEGIN');
    try {
      _writeClockGuard(effectiveNow);
      final cutoff = effectiveNow - const Duration(days: 30).inMilliseconds;
      _db.execute(
          'UPDATE photo_meta SET deleted = 2, deleted_at = NULL, '
          'deleted_reason = ? WHERE deleted = 1 '
          'AND deleted_at IS NOT NULL AND deleted_at < ?',
          // B5 CRACK-m1purge：到期清理写 'expired'（可被 UI 精确披露为
          // 「自动清理」），不再冒充 user。WHERE deleted=1 保证 external
          // 减量墓碑（本就 deleted=2）不会落入本窗口被改写。
          [deletedReasonExpired, cutoff]);
      final n = _db.updatedRows;
      _db.execute('COMMIT');
      return n;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// clock_guard 单行表读值（无行=null）。正身由 v32 迁移创建；此处
  /// CREATE TABLE IF NOT EXISTS 只作旧库/测试夹具直挂 DAO 时的防御性兜底，
  /// 幂等且廉价，避免「表不存在」异常分支。
  int? _readClockGuard() {
    _db.execute('CREATE TABLE IF NOT EXISTS clock_guard('
        'id INTEGER PRIMARY KEY CHECK (id = 1), '
        'last_seen_ms INTEGER NOT NULL)');
    final rows = _db.select('SELECT last_seen_ms FROM clock_guard WHERE id = 1');
    return rows.isEmpty ? null : rows.first['last_seen_ms'] as int;
  }

  void _writeClockGuard(int ms) {
    _db.execute(
        'INSERT INTO clock_guard (id, last_seen_ms) VALUES (1, ?) '
        'ON CONFLICT(id) DO UPDATE SET last_seen_ms = excluded.last_seen_ms',
        [ms]);
  }

  /// 回填簇 size = 当前活成员数（A9；deleted 翻转同事务内调用）。
  /// T5 批量优化：单条聚合 UPDATE 避免逐簇全表扫描。
  void _recountClusterSizes(List<String> cids) {
    if (cids.isEmpty) return;
    final placeholders = List.filled(cids.length, '?').join(', ');
    _db.execute(
        'UPDATE cluster SET size = ('
        '  SELECT COUNT(*) FROM photo_cluster pc '
        '  JOIN photo_meta pm ON pm.id = pc.photo_id '
        '  WHERE pc.cluster_id = cluster.cluster_id AND pm.deleted = 0'
        ') WHERE cluster_id IN ($placeholders)', cids);
  }

  /// doc 域簇 id 形状（d+四位数字，cluster_controller 命名口径）。
  /// dissolve_/move_ 等整理单例不带域前缀，走 visual_vec 优先。
  static final RegExp _docClusterIdShape = RegExp(r'^d\d{4}$');

  /// 重算受影响簇质心 = 活成员（deleted=0）归一化向量的均值（N1 内容半边）。
  /// 增量链（assignIncremental）按归一化向量滑动质心，本均值口径与其一致。
  /// 向量空间按簇域路由：d+四位数字 = doc 文本域（ocr_full_vec），其余
  /// （c/s/整理单例）= visual_vec 缺失退 ocr_full_vec（与 cluster_service
  /// 单例/整理路径同款）。成员向量维度取最小维（与本链 cos 截断口径一致）；
  /// 无活成员向量则保留原质心（待下轮重聚收口），损坏向量行跳过不炸事务。
  void _recomputeClusterCentroids(List<String> cids) {
    for (final cid in cids) {
      final members = [
        for (final r in _db.select(
            'SELECT pc.photo_id FROM photo_cluster pc '
            'JOIN photo_meta pm ON pm.id = pc.photo_id '
            'WHERE pc.cluster_id = ? AND pm.deleted = 0', [cid]))
          r['photo_id'] as String,
      ];
      if (members.isEmpty) continue; // 簇已无活成员：size=0，质心留待重聚
      final docDomain = _docClusterIdShape.hasMatch(cid);
      final vecs = <Float32List>[];
      for (final pid in members) {
        var v = _loadVec(docDomain ? 'ocr_full_vec' : 'visual_vec', pid);
        if (v == null && !docDomain) {
          v = _loadVec('ocr_full_vec', pid); // 单例/整理簇的回退（既有 idiom）
        }
        if (v != null) vecs.add(v);
      }
      if (vecs.isEmpty) continue;
      final n = vecs.map((v) => v.length).reduce(math.min);
      final cent = Float32List(n);
      for (final v in vecs) {
        final nv = _normalizeVec(v);
        for (var k = 0; k < n; k++) {
          cent[k] += nv[k];
        }
      }
      for (var k = 0; k < n; k++) {
        cent[k] /= vecs.length;
      }
      _db.execute(
          'UPDATE cluster SET centroid = ? WHERE cluster_id = ?',
          [
            cent.buffer
                .asUint8List(cent.offsetInBytes, cent.lengthInBytes),
            cid,
          ]);
    }
  }

  /// 点查成员向量（dim 按字节长推算，同 cluster_dao._decodeAuto 口径）。
  Float32List? _loadVec(String table, String pid) {
    final rows =
        _db.select('SELECT vec FROM $table WHERE photo_id = ?', [pid]);
    if (rows.isEmpty) return null;
    final bytes = rows.first['vec'] as Uint8List;
    if (bytes.isEmpty || bytes.length % 4 != 0) return null;
    return Float32List.view(bytes.buffer, bytes.offsetInBytes, bytes.length ~/ 4);
  }

  /// L2 归一化（同 cluster_service._normalize 口径）。
  static Float32List _normalizeVec(Float32List v) {
    var s = 0.0;
    for (var i = 0; i < v.length; i++) {
      s += v[i] * v[i];
    }
    s = math.sqrt(s);
    final o = Float32List(v.length);
    if (s == 0) return o;
    for (var i = 0; i < v.length; i++) {
      o[i] = v[i] / s;
    }
    return o;
  }

  /// 重算 person.size = 活脸数（JOIN photo_meta.deleted=0）+ cover 失效重选。
  /// 软删/恢复/缺席标记同事务内调用。
  /// T5 批量优化：仅更新有脸的 person / cover 失效的 person，避免全表扫描。
  void _recountPersonSizesAndCovers() {
    // 重算 person.size = 活脸数（仅更新有脸的 person）
    _db.execute(
        'UPDATE person SET size = ('
        '  SELECT COUNT(*) FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE f.person_id = person.id AND pm.deleted = 0'
        ') WHERE id IN (SELECT DISTINCT person_id FROM face)');
    // 重算 cover 被软删照片的 person 的 cover_face_id（仅更新 cover 失效的 person）
    _db.execute(
        'UPDATE person SET cover_face_id = ('
        '  SELECT f.id FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE f.person_id = person.id AND pm.deleted = 0 '
        '  ORDER BY f.score * f.eye_ratio * (f.x2 - f.x1) * (f.y2 - f.y1) DESC '
        '  LIMIT 1'
        ') '
        'WHERE cover_face_id IN ('
        '  SELECT f.id FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE pm.deleted != 0'
        ')');
  }

  /// 未软删行数（includeDeleted=true 时统计全表）。
  int count({bool includeDeleted = false}) {
    final rows = _db.select(
      'SELECT COUNT(*) c FROM photo_meta'
      '${includeDeleted ? '' : ' WHERE deleted = 0'}',
    );
    return rows.first['c'] as int;
  }

  /// 最大活 id（字典序；无活行为空串）；供轮内快照校验（P7）。
  String maxId() {
    final rows =
        _db.select('SELECT MAX(id) m FROM photo_meta WHERE deleted = 0');
    return (rows.first['m'] as String?) ?? '';
  }

  /// 全量列表（验收导出/调试用；MVP 万级规模可直接载入）。
  /// [newestFirst]=true 供 enrich todo（A1 2026-10-23）：nulls-last 语义
  /// （IS NULL=false 排在前）与 listAll 一致，仅方向翻转为降序，最新照片
  /// 先 enrich。其余消费方依赖升序，勿传 true。
  List<PhotoMeta> listAll({bool newestFirst = false}) => _db
      .select('SELECT $_cols FROM photo_meta WHERE deleted = 0 '
          'ORDER BY exif_time IS NULL, exif_time${newestFirst ? ' DESC' : ''}')
      .map(_fromRow)
      .toList();

  /// GPS 照片列表（地图视图数据源）：deleted=0 且 gps_lat/gps_lng 均非 null，
  /// 按 exif_time 降序（最新在前）。
  List<PhotoMeta> listWithGps() => _db
      .select('SELECT $_cols FROM photo_meta WHERE deleted = 0 '
          'AND gps_lat IS NOT NULL AND gps_lng IS NOT NULL '
          'ORDER BY exif_time DESC')
      .map(_fromRow)
      .toList();

  /// 收藏状态翻转（F1 收藏 MVP，schema v28）。id 不存在时 UPDATE affected=0
  /// 静默（不抛错）。
  void setFavorite(String id, bool fav) => setFavoriteBatch([id], fav);

  /// 批量收藏（T8 N+1 修复）。单条 SQL IN 批量更新，避免循环调用。
  void setFavoriteBatch(Iterable<String> ids, bool fav) {
    if (ids.isEmpty) return;
    final placeholders = List.filled(ids.length, '?').join(', ');
    _db.execute(
      'UPDATE photo_meta SET is_favorite = ? WHERE id IN ($placeholders)',
      [fav ? 1 : 0, ...ids],
    );
  }

  /// 收藏列表（deleted=0 且 is_favorite=1，按 exif_time 降序）。
  List<PhotoMeta> listFavorites() => _db
      .select('SELECT $_cols FROM photo_meta WHERE deleted = 0 '
          'AND is_favorite = 1 ORDER BY exif_time DESC')
      .map(_fromRow)
      .toList();

  /// 收藏计数（deleted=0 且 is_favorite=1）。
  int favoritesCount() {
    final rows = _db.select(
        'SELECT COUNT(*) c FROM photo_meta WHERE deleted = 0 AND is_favorite = 1');
    return rows.first['c'] as int;
  }

  /// 可自动复活的墓碑 id：仅限系统相册文件消失（external）产生的墓碑。
  /// 用户永久隐藏、回收站到期、来源不明的存量墓碑一律不在此集合内——
  /// 它们的媒体文件往往仍在 MediaStore，若按 storeIds 求交就会把用户
  /// 明确隐藏的照片悄悄放回相册。
  Set<String> externallyMissingTombstonedIds() {
    _ensureDeletedReasonColumn();
    return {
      for (final r in _db.select(
          'SELECT id FROM photo_meta WHERE deleted = 2 '
          'AND deleted_reason = ?', [deletedReasonExternal]))
        r['id'] as String,
    };
  }

  /// 不可复活墓碑 id：用户永久隐藏（user）、到期（expired）与来源不明
  /// （NULL/其它）墓碑。只供派生数据（人脸裁片）清理；revive 只认 external，
  /// 故这些墓碑不会复活，清掉裁片不产生可见变化；复活对账仍用
  /// [externallyMissingTombstonedIds]（外部缺席裁片保留，文件回归可复活）。
  Set<String> permanentTombstonedIds() {
    _ensureDeletedReasonColumn();
    return {
      for (final r in _db.select(
          'SELECT id FROM photo_meta WHERE deleted = 2 '
          'AND (deleted_reason IS NULL OR deleted_reason <> ?)',
          [deletedReasonExternal]))
        r['id'] as String,
    };
  }

  /// 旧版墓碑 id 列表（仅历史测试夹具保留）。**破坏性对账禁用**：它不区分
  /// 用户隐藏与外部文件消失，会复活用户明确隐藏的照片。生产请改用
  /// [externallyMissingTombstonedIds]。
  @Deprecated('用 externallyMissingTombstonedIds；此 API 仅供旧测试夹具')
  Set<String> tombstonedIds() => {
        for (final r in _db.select('SELECT id FROM photo_meta WHERE deleted = 2'))
          r['id'] as String,
      };

  /// 墓碑复活（Task 7）：仅复活外部缺席墓碑，且清掉 deleted_at/来源标记。
  /// **不 clobber is_favorite 或其他列**；deleted=1（回收站）不复活。
  /// 同事务重算受影响簇 size/质心与人物 size/cover（N1 契约，见 markAbsent）。
  /// 返回受影响行数。
  int revive(Iterable<String> ids) {
    _ensureDeletedReasonColumn();
    if (ids.isEmpty) return 0;
    final idList = ids.toList();
    final pp = idList.map((_) => '?').join(',');
    return _setDeletedFlag(
      idList,
      'SET deleted = 0, deleted_at = NULL, deleted_reason = NULL',
      'WHERE deleted = 2 AND deleted_reason = ? AND id IN ($pp)',
      [deletedReasonExternal, ...idList],
    );
  }

  /// 全部已知 id（含软删行）——增量 diff 用：软删照片不得当「新增」重灌
  /// （幻影计数+白跑预处理；重灌无害因 upsert deleted=MAX 防复活）。
  Set<String> allIds() => {
        for (final r in _db.select('SELECT id FROM photo_meta'))
          r['id'] as String,
      };

  /// 存活 id 列表（deleted=0）——全选功能数据源。
  List<String> aliveIds() => [
        for (final r in _db.select(
            'SELECT id FROM photo_meta WHERE deleted = 0'))
          r['id'] as String,
      ];

  PhotoMeta _fromRow(Row row) => PhotoMeta(
        id: row['id'] as String,
        path: row['path'] as String,
        dirName: row['dir_name'] as String?,
        sha256: row['sha256'] as String,
        thumbPath: row['thumb_path'] as String?,
        phash: row['phash'] as int?,
        dhash: row['dhash'] as int?,
        exifTime: row['exif_time'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(row['exif_time'] as int),
        timeSource: TimeSource.values.firstWhere(
          (e) => e.name == row['time_source'],
          orElse: () => TimeSource.none,
        ),
        gpsLat: row['gps_lat'] as double?,
        gpsLng: row['gps_lng'] as double?,
        width: row['width'] as int,
        height: row['height'] as int,
        orientation: row['orientation'] as int?,
        modality: MediaModality.values.firstWhere(
          (e) => e.name == row['modality'],
          orElse: () => MediaModality.photo,
        ),
        mediaSource: MediaSource.values.firstWhere(
          (e) => e.name == (row['media_source'] as String? ?? 'saved'),
          orElse: () => MediaSource.saved,
        ),
        textDominant: (row['text_dominant'] as int? ?? 0) == 1,
        visVecId: row['vis_vec_id'] as String?,
        txtVecId: row['txt_vec_id'] as String?,
        deleted: (row['deleted'] as int) != 0,
        createdAt: row['created_at'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
        fileName: row['file_name'] as String?,
        carrier: row['carrier'] as String?,
        carrierConf: row['carrier_conf'] as double?,
        carrierSrc: row['carrier_src'] as String?,
        isFavorite: (row['is_favorite'] as int? ?? 0) == 1,
        kind: row['kind'] as String? ?? 'image',
        durationMs: row['duration_ms'] as int?,
      );
}
