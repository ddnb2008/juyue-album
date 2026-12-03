import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../config/app_config.dart';
import '../../features/local_mode/active_mode.dart';
import 'cluster_dao.dart';
import 'dedup_merge_dao.dart';
import 'event_dao.dart';
import 'face_dao.dart';
import 'ocr_full_vec_dao.dart';
import 'ocr_meta_dao.dart';
import 'photo_meta_dao.dart';
import 'photo_tag_dao.dart';
import 'text_block_vec_dao.dart';
import 'user_album_dao.dart';
import 'agent_session_dao.dart' show AgentSessionDao;
import 'agent_memory_dao.dart';
import 'vec_store.dart';

/// 数据库打开/迁移失败（文件损坏、磁盘满、半迁移）。上层据此显示可重试错误屏。
class DatabaseOpenException implements Exception {
  DatabaseOpenException(this.cause, this.message);
  final Object cause;
  final String message;
  @override
  String toString() => 'DatabaseOpenException: $message ($cause)';
}

/// SQLite 数据库门面：打开、PRAGMA、schema 迁移、DAO 暴露。
///
/// 迁移采用 PRAGMA user_version 递增（开发规划 S1；后续版本见各 Sprint）：
/// - v1（S1）：photo_meta 表。
/// - v2（S2）：visual_vec/text_vec 表（BLOB float32 小端；text_vec 于 v36 退役）。
/// - v3（S3）：rerank_cache 表（query_hash, photo_id → score 持久缓存；v36 退役）。
/// - v4（S4a）：ocr_meta 表（OCR 文本/密度/状态）。
/// - v5（S4b）：text_block_vec 表（OCR 文本块向量，块级多行；v36 退役）。
/// - v6（S4c）：cluster/photo_cluster 表（贪心聚类 T*=0.45）。
/// - v7（S5）：event/photo_event/travel 表（48h 切分 + B2 聚合）。
/// - v8（S5/B3）：event_index 表（三级实体文本向量索引，内容 hash 失效）。
/// - v9（B6）：photo_meta 加 file_name 列（文件名时间戳层依赖）。
/// - v10（B9）：photo_meta 加 dhash 列 + dedup_merge 表（事前合并层，
///   stage1=dHash≤8 省 embed / stage2=cos≥0.95 省 OCR·文本向量）。
/// - v11（检索 v3）：cluster 加 rep_photo_id 列（簇代表图，窗验送判对象；
///   旧数据 NULL 由查询兜底 = 质心最近成员）。
/// - v12（检索 v18）：text_block_vec3 表（OCR 文本块向量 v3 空间，
///   DashScope text-embedding-v3）+ cluster_label_vec 表（簇名 v3 向量，
///   标签通道召回资产，name 内容 hash 失效重建；v36 退役）。
/// - v13（簇链移植一期）：photo_tag 表（8 类锚文本 + danbooru 原始标签 +
///   质量分，tagger_controller 消费，命名服务/事件命名联动依赖）。
/// - v14（enrich 模式）：ocr_full_vec 表（OCR 全文向量，1024 维）。
/// - v15（事件名保留）：event 加 name_src 列（'fallback'=三级兜底 /
///   'vlm'=V7 看图命名）。事件 rebuild 全删全插时按成员集匹配回写
///   VLM 名（否则新照片触发管线即冲掉全部 VLM 重命名）。
/// - v16（向量模型切换，2026-09-17）：豆包→WeMM。visual_vec 存在非当前
///   模型名的旧行 → 一次性清理全部向量派生表（visual_vec/event_index/
///   cluster/photo_cluster/dedup_merge/photo_tag），管线幂等重 derive。
///   清空后条件自然为假（幂等）；换模型 inherently 全量，无增量回滚。
/// - v17（向量模型切换，2026-09-19）：WeMM→tongyi-embedding-vision-plus。
///   与 v16 同构——模型名判断条件不同（AppConfig.embeddingModel 已指向
///   'TongyiPlus'），清理逻辑一致。已发布版本的 DDL 禁止修改，只能追加新版本。
/// - v18（modality 正交拆分，2026-09-23）：photo_meta 加 media_source/
///   text_dominant 列（媒介 × 内容域正交判定，modality 降为派生兼容层），
///   附粗回填 UPDATE；精确值由管线 recomputeModalityAll 全量 derive 覆盖。
/// - v19（dedup 污染清洗，2026-09-26）：enrich 拷贝行（36 张假 OCR）+
///   dedup 成员的拷贝向量/标签作废 + dedup_merge 全清（新阈值全量重算），
///   管线幂等重 derive。
/// - v20（SO 载体分流，2026-09-26）：photo_meta 加 carrier/carrier_conf/
///   carrier_src 三列（判定一次永不重算，重扫 upsert 不覆盖）+ dir_route
///   表（第 0.5 层目录路由缓存，含 pass 记录防重查）。
/// - v21（文本向量换模，2026-09-27）：qwen3.7-text-embedding-flash →
///   标准版。旧 flash 空间向量作废（ocr_full_vec + text_block_vec3 全清），
///   管线幂等重 derive——块由 ocrvec 块级嵌入补、全文由 ocrvec 前置
///   全文补嵌步（backfillOcrFullVecs）补。query 侧同常量切换，无混用。
/// - v22（M6 agent，2026-10-03）：用户资产三表 user_album/album_photo/
///   user_tag（相册与手打标，独立于管线派生表重建周期，spec §3.4）。
/// - v23（M6 agent 批次五，2026-10-07）：agent_session 会话存储单表。
/// - v24（回收站地基，2026-10-09）：photo_meta 加 deleted_at 列（软删时间戳，
///   30 天窗口到期判据）。
/// - v25（agent_memory v1，2026-10-12）：KV 表，存储用户忽略的清理方向指纹。
/// - v26（人脸识别批一，2026-10-18）：face_meta/face/person 三表（端侧
///   SCRFD/ArcFace 推理结果存储；reface 调试命令全量重跑用）。
/// - v31（簇名溯源，2026-11-10）：cluster 加 name_src 列（'auto'=管线/VLM
///   命名 / 'user'=用户手动命名）。用户起的名字重聚类后保留，系统起的可覆盖。
///   旧行默认 'auto'（保守：无法区分既有名字来源，一律当系统名处理）。
/// - v32（墓碑来源，2026-11-11）：photo_meta 加 deleted_reason 列
///   （external=系统相册文件消失，user=用户隐藏/回收站到期）。
///   旧墓碑无法反推来源，一律回填 'user' 保守不自动复活。
/// - v34（重扫指纹索引，2026-11-21 批 C）：photo_meta 加 fp_size/fp_mtime
///   两列（asset.fileSize 字节数 + MediaStore DATE_MODIFIED 秒），
///   NULL=未指纹化，零回填——下一次全量扫描逐页懒回填。重扫命中
///   (size,mtime) 且缩略图仍在时跳过整文件 SHA/EXIF 路径；两列永不
///   参与 PhotoMeta 映射/upsert，唯一写路径=PhotoMetaDao.writeScanFingerprint。
/// - v36（2026-11-26，E3/S14 死表清理）：退役四张自建立起无写入口的死表
///   text_vec / rerank_cache / text_block_vec（含 idx_tbv_photo）/
///   cluster_label_vec——onCreate 不再建，迁移整体 DROP。不保留任何一张
///   给 v35 及更早的包：其检索每次执行 `db.clusterLabelVec.loadAll()`，
///   打开 v36 库会报 no such table；只有 debug 降级安装能走到
///   （Android 禁止 release 降级）。
class AppDatabase {
  AppDatabase._(
    this.db,
    this.photoMeta,
    this.visualVec,
    this.ocrMeta,
    this.clusterDao,
    this.eventDao,
    this.dedupMerge,
    this.textBlockVec3,
    this.photoTag,
    this.ocrFullVec,
    this.userAlbum,
    this.agentSession,
    this.agentMemory,
    this.faceDao,
    this.file,
  );

  /// 当前 schema 版本（新增迁移时递增并追加对应 DDL）。
  ///
  /// v33（2026-11-18，b3-cluster-radius-gate 批）：cluster 表补逐簇嵌入模型
  /// 指纹列 `embed_fp`（TEXT NOT NULL DEFAULT ''）。空串=旧行未知/未重聚，
  /// 首次全量重聚后写实（真值源=照片侧模型常量+域前缀+向量长度）。
  /// 增量指派据此拒绝跨模型向量混入；指纹缺席触发一次全量重聚（T7 谓词）。
  ///
  /// v34（2026-11-21，批 C 重扫索引）：photo_meta 补 (size,mtime) 指纹列
  /// fp_size/fp_mtime（INTEGER，NULL=未指纹化）。升级零回填：只 ALTER，
  /// 不跑任何全文件 pass；下一次全量扫描按页懒写。
  ///
  /// v35（2026-11-25，review-fix-1）：person 补 user_touched 标记列
  /// （INTEGER NOT NULL DEFAULT 0）。用户显式拆分/合并的人物标 1，
  /// 后台自动质心合并与自省不得改写；旧行统一 0（历史动作无从识别）。
  ///
  /// v36（2026-11-26，E3/S14）：退役四张死表（text_vec/rerank_cache/
  /// text_block_vec+idx_tbv_photo/cluster_label_vec），详见文件头说明。
  static const int schemaVersion = 36;

  final Database db;
  final PhotoMetaDao photoMeta;
  final VecStore visualVec;
  final OcrMetaDao ocrMeta;
  final ClusterDao clusterDao;
  final EventDao eventDao;

  /// B9 事前合并层（stage1 dHash≤8 / stage2 cos≥0.95）。
  final DedupMergeDao dedupMerge;

  /// 检索 v18：OCR 文本块向量 v3 空间（text-embedding-v3）。
  final TextBlockVecDao textBlockVec3;

  /// 簇链移植一期：图片标签（8 类锚文本 + danbooru 原始标签 + 质量分）。
  final PhotoTagDao photoTag;

  /// OCR 全文向量（1024 维，qwen3.7-text-embedding；enrich 返回+端侧补嵌）。
  final OcrFullVecDao ocrFullVec;

  /// 用户资产 DAO（M6 agent，schema v22）：用户相册与手打标。
  final UserAlbumDao userAlbum;

  /// agent 会话 DAO（M6 批次五，schema v23）。
  final AgentSessionDao agentSession;

  /// agent 记忆 DAO（v1：ignored-proposal，schema v25）。
  final AgentMemoryDao agentMemory;

  /// 人脸 DAO（2026-10-18，schema v26）：face_meta/face/person。
  final FaceDao faceDao;
  final File file;

  /// DB 文件名（openAt 接收的路径中的文件名部分；用于 enrich 模式/库一致性校验）。
  String get fileName => file.uri.pathSegments.last;

  /// 打开应用支持目录下的 DB 文件（按 ActiveModePrefs 分派：cloud=album.db，local=`album_local_&lt;space&gt;.db`）。
  static Future<AppDatabase> open() async {
    final dir = await getApplicationSupportDirectory();
    final fileName = await ActiveModePrefs.dbFileName();
    return openAt(File(p.join(dir.path, fileName)));
  }

  /// 指定文件打开（测试用；不存在则连同父目录创建）。
  ///
  /// 打开/迁移任一步失败：关闭已开句柄并抛 [DatabaseOpenException]
  /// （原错误挂 cause 不吞）——上层可据此出可重试错误屏，而非裸 SqliteException。
  static AppDatabase openAt(File file, {bool verifyIntegrity = true}) {
    if (!file.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    Database? db;
    try {
      db = sqlite3.open(file.path);
      db.execute('PRAGMA journal_mode = WAL;');
      // WAL+NORMAL 提交不 fsync，进程被杀零丢失、断电仅丢 checkpoint 后窗口；扫描/enrich 全链可重跑（T7 单行事务前置）。
      db.execute('PRAGMA synchronous = NORMAL;');
      db.execute('PRAGMA foreign_keys = ON;');
      db.execute('PRAGMA busy_timeout = 5000;');
      if (verifyIntegrity) {
        // 只做 quick_check(1)：integrity_check 全量逐页扫描，2137 张照片的
        // 库每次开库都付一次可测量的 IO 成本；quick_check 是标准轻量门，
        // 仍能抓住页/btree 损坏。verifyIntegrity=false 供刻意造坏库的测试用。
        final check = db.select('PRAGMA quick_check(1)');
        final ok = check.isNotEmpty && check.first.values.first == 'ok';
        if (!ok) {
          db.close();
          db = null;
          throw DatabaseOpenException(StateError('integrity'), '资料库损坏');
        }
      }
      final current =
          db.select('PRAGMA user_version').first.values.first as int;
      _migrate(db, current);
    } on Object catch (e) {
      db?.close();
      if (e is DatabaseOpenException) rethrow;
      throw DatabaseOpenException(e, '资料库打不开');
    }

    // ocr_full_vec 维度按库推断：云档=1024（MaaS 文本），本地档=768（egg 文本塔）。
    // 多数派 length 防Transient 混合维（异维行清理由 localvecpurge 负责）；空表回退 1024。
    var ocrDim = 1024;
    try {
      // #350：混合维度时按多数派推断；平局时优先大维度（n DESC 兜底）。
      final dimRow = db.select(
        'SELECT length(vec) AS n, COUNT(*) AS c FROM ocr_full_vec GROUP BY n ORDER BY c DESC, n DESC LIMIT 1',
      );
      if (dimRow.isNotEmpty) {
        final n = dimRow.first['n'] as int;
        if (n > 0 && n % 4 == 0) ocrDim = n ~/ 4;
      }
    } catch (_) {
      /* 表不存在（极老库）→ 默认 */
    }

    final photoMetaDao = PhotoMetaDao(db);
    // 30 天窗口到期清除（懒触发：每次开库一条 UPDATE）。尽力而为：clock_guard
    // 懒建/守卫写入遇 SQLITE_BUSY 等瞬时故障不应把整个库判成「打不开」——
    // 吞掉本轮清理（下轮开库重试），与上方 ocrDim 探针同一宽限姿态。
    try {
      final n = photoMetaDao.purgeExpired();
      if (n > 0) {
        debugPrint('[album-db] 回收站到期清理 $n 张（转为永久删除）');
      }
    } catch (e) {
      debugPrint('[album-db] purgeExpired 失败（$e），跳过本轮清理');
    }
    return AppDatabase._(
      db,
      photoMetaDao,
      VecStore(db, table: 'visual_vec'),
      OcrMetaDao(db),
      ClusterDao(db),
      EventDao(db),
      DedupMergeDao(db),
      TextBlockVecDao(db),
      PhotoTagDao(db),
      OcrFullVecDao(db, expectedDim: ocrDim),
      UserAlbumDao(db),
      AgentSessionDao(db),
      AgentMemoryDao(db),
      FaceDao(db),
      file,
    );
  }

  /// 迁移整体事务包装：任一版本 DDL/清理失败即 ROLLBACK 并原样上抛
  /// （openAt 捕获后包装为 DatabaseOpenException）。user_version 为事务性
  /// PRAGMA（写入 DB 头页，随事务回滚还原）——半迁移既不留残缺 schema
  /// 也不虚标版本号，下次打开整体重跑。
  static void _migrate(Database db, int from) {
    db.execute('BEGIN');
    try {
      _migrateSteps(db, from);
      db.execute('PRAGMA user_version = $schemaVersion;');
      db.execute('COMMIT');
    } on Object {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 语句级失败可能已令 SQLite 自动回滚，此处幂等兜底
      }
      rethrow;
    }
  }

  static void _migrateSteps(Database db, int from) {
    if (from < 1) {
      db.execute(_schemaV1);
    }
    if (from < 2) {
      db.execute(_schemaV2);
    }
    if (from < 4) {
      db.execute(_schemaV4);
    }
    if (from < 6) {
      db.execute(_schemaV6);
    }
    if (from < 7) {
      db.execute(_schemaV7);
    }
    if (from < 8) {
      db.execute(_schemaV8);
    }
    if (from < 9) {
      // B6：ADD COLUMN 幂等（重装/多实例场景）。
      if (!_hasCol(db, 'photo_meta', 'file_name',
          expectedType: 'TEXT', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN file_name TEXT');
      }
    }
    if (from < 10) {
      // B9：ADD COLUMN 幂等 + 合并层表。
      if (!_hasCol(db, 'photo_meta', 'dhash',
          expectedType: 'INTEGER', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN dhash INTEGER');
      }
      db.execute(_schemaV10);
    }
    if (from < 11) {
      // 检索 v3：cluster 加 rep_photo_id（幂等；旧行 NULL=查询兜底）。
      if (!_hasCol(db, 'cluster', 'rep_photo_id',
          expectedType: 'TEXT', expectedNotNull: false)) {
        db.execute('ALTER TABLE cluster ADD COLUMN rep_photo_id TEXT');
      }
    }
    if (from < 12) {
      // 检索 v18：双空间文本向量 + 标签通道资产。
      db.execute(_schemaV12);
    }
    if (from < 13) {
      // 簇链移植一期：图片标签表。
      db.execute(_schemaV13);
    }
    if (from < 14) {
      // enrich 模式：OCR 全文向量表（1024 维，qwen3.7-text-embedding-flash）。
      db.execute(_schemaV14);
    }
    if (from < 15) {
      // 事件名保留：name_src 标记（幂等，重装/多实例场景）。
      if (!_hasCol(db, 'event', 'name_src',
          expectedType: 'TEXT', expectedNotNull: true)) {
        db.execute(
          "ALTER TABLE event ADD COLUMN name_src TEXT NOT NULL DEFAULT 'fallback'",
        );
      }
    }
    if (from < 17) {
      // 向量模型切换（2026-09-19 WeMM→tongyi-embedding-vision-plus）：
      // 与 v16 同构——visual_vec 存在非当前模型名的行 → 清理全部向量
      // 派生表，管线 runIfNeeded 幂等重 derive。
      final models = db
          .select('SELECT DISTINCT model FROM visual_vec')
          .map((r) => r['model'] as String)
          .toSet();
      if (models.any((m) => m != AppConfig.embeddingModel)) {
        db.execute('DELETE FROM visual_vec');
        db.execute('DELETE FROM event_index');
        db.execute('DELETE FROM cluster');
        db.execute('DELETE FROM photo_cluster');
        db.execute('DELETE FROM dedup_merge');
        db.execute('DELETE FROM photo_tag');
      }
    }
    if (from < 18) {
      // 架构契约 v18：媒介 × 内容域正交判定（modality 降为派生兼容层）。
      if (!_hasCol(db, 'photo_meta', 'media_source',
          expectedType: 'TEXT', expectedNotNull: true)) {
        db.execute(
          "ALTER TABLE photo_meta ADD COLUMN media_source TEXT NOT NULL DEFAULT 'saved'",
        );
      }
      if (!_hasCol(db, 'photo_meta', 'text_dominant',
          expectedType: 'INTEGER', expectedNotNull: true)) {
        db.execute(
          'ALTER TABLE photo_meta ADD COLUMN text_dominant INTEGER NOT NULL DEFAULT 0',
        );
      }
      // 粗回填（近似值）：精确值由 recomputeModalityAll 每轮全量 derive 覆盖。
      db.execute("""
UPDATE photo_meta SET
  media_source = CASE
    WHEN dir_name = 'CamScanner' OR dir_name LIKE '%扫描%' THEN 'scan'
    WHEN lower(coalesce(dir_name,'')) LIKE '%screenshot%'
      OR lower(coalesce(file_name,'')) LIKE 'screenshot%'
      OR lower(coalesce(file_name,'')) LIKE '%snapshot%' THEN 'screenshot'
    WHEN time_source = 'exif' THEN 'camera'
    ELSE 'saved' END,
  text_dominant = CASE WHEN (
    SELECT coalesce(density,0) FROM ocr_meta WHERE photo_id = photo_meta.id
  ) >= 0.045 AND (
    SELECT coalesce(n_blocks,0) FROM ocr_meta WHERE photo_id = photo_meta.id
  ) >= 4 THEN 1 ELSE 0 END
""");
    }
    if (from < 19) {
      // dedup 污染清洗（2026-09-26）：enrich 拷贝行（36 张假 OCR）+
      // dedup 成员的拷贝向量/标签全部作废，管线幂等重 derive（补真
      // OCR/重嵌/本地锚补标）。顺序：先删引用 ocr_meta 标记的子表，
      // 再删标记行，最后清空 dedup_merge（新阈值下全量重算）。
      // 取舍：visual_vec/photo_tag 删除范围是全部 dedup 成员（116 张）
      // 而非仅 36——拷贝行无标记无法精确区分，多删的真重复成员由
      // vectorize/本地锚兜底重补（幂等，成本厘级）。
      // 幂等：以 source 标记行为准，删完自然为空集。
      db.execute("""DELETE FROM text_block_vec3 WHERE photo_id IN
        (SELECT photo_id FROM ocr_meta WHERE source='enrich_fc_copy')""");
      db.execute("""DELETE FROM ocr_full_vec WHERE photo_id IN
        (SELECT photo_id FROM ocr_meta WHERE source='enrich_fc_copy')""");
      db.execute("""DELETE FROM visual_vec WHERE photo_id IN
        (SELECT member_id FROM dedup_merge)""");
      db.execute("""DELETE FROM photo_tag WHERE photo_id IN
        (SELECT member_id FROM dedup_merge)""");
      db.execute("DELETE FROM ocr_meta WHERE source='enrich_fc_copy'");
      db.execute('DELETE FROM dedup_merge');
    }
    if (from < 20) {
      // SO 载体分流（2026-09-26）：carrier 三列幂等 ALTER（同 v18/v19
      // 模式，重装/多实例场景）+ 目录路由缓存表。旧行三列 NULL=未判，
      // 管线 carrier 阶段增量补判。
      if (!_hasCol(db, 'photo_meta', 'carrier',
          expectedType: 'TEXT', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN carrier TEXT');
      }
      if (!_hasCol(db, 'photo_meta', 'carrier_conf',
          expectedType: 'REAL', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN carrier_conf REAL');
      }
      if (!_hasCol(db, 'photo_meta', 'carrier_src',
          expectedType: 'TEXT', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN carrier_src TEXT');
      }
      db.execute(_schemaV20);
    }
    if (from < 21) {
      // 文本向量换模（2026-09-27 flash→标准版）：旧 flash 空间的两张
      // 文本向量表全清，管线幂等重 derive（块由 ocrvec 补、全文由
      // backfillOcrFullVecs 补）。视觉空间（tongyi）不受影响。
      db.execute('DELETE FROM ocr_full_vec');
      db.execute('DELETE FROM text_block_vec3');
    }
    if (from < 22) {
      db.execute(_schemaV22);
    }
    if (from < 23) {
      // M6 批次五：agent 会话存储（每会话一行，entries+history 整体
      // JSON blob；30MB 硬边界由 DAO evictOverCap 执行，spec 拍板③）。
      db.execute(_schemaV23);
    }
    if (from < 24) {
      // 回收站地基（2026-10-09）：photo_meta 加 deleted_at 列（软删时间戳，
      // 30 天窗口到期判据）。幂等 ALTER（PRAGMA table_info 守卫）。
      // 老库既有软删行回填时间戳：从升级日起算 30 天（可见于回收站，
      // 而非升级即消失）。
      if (!_hasCol(db, 'photo_meta', 'deleted_at',
          expectedType: 'INTEGER', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN deleted_at INTEGER');
      }
      db.execute(
        'UPDATE photo_meta SET deleted_at = ? WHERE deleted = 1 '
        'AND deleted_at IS NULL',
        [DateTime.now().millisecondsSinceEpoch],
      );
    }
    if (from < 25) {
      // agent_memory：KV 表，存储用户忽略的清理方向指纹（v1：ignored-proposal）。
      db.execute(_schemaV25);
    }
    if (from < 26) {
      // 人脸识别（2026-10-18）：face_meta 扫描标记（镜像 ocr_meta 语义）+
      // face 逐脸行（512 维 vec BLOB + bbox + 对齐裁片路径）+ person
      // 人物（命名/质心/成员数/封面）。reface 调试命令全量重跑用。
      db.execute(_schemaV26);
    }
    if (from < 27) {
      // 人脸质量批（2026-10-20）：face 表加 eye_ratio 列（双眼欧氏距/框宽，
      // 展示层过滤用——纯侧/背人物不进横滑栏）。DEFAULT 1.0 掩护迁移瞬间旧行，
      // reface 重跑后全为真值。
      if (!_hasCol(db, 'face', 'eye_ratio',
          expectedType: 'REAL', expectedNotNull: true)) {
        db.execute(
          'ALTER TABLE face ADD COLUMN eye_ratio REAL NOT NULL DEFAULT 1.0',
        );
      }
    }
    if (from < 28) {
      // 收藏 MVP（2026-10-25）：photo_meta 加 is_favorite 列（INTEGER 0/1，
      // 默认未收藏）。幂等 ALTER（PRAGMA table_info 守卫）。
      if (!_hasCol(db, 'photo_meta', 'is_favorite',
          expectedType: 'INTEGER', expectedNotNull: true)) {
        db.execute(
          'ALTER TABLE photo_meta ADD COLUMN is_favorite INTEGER NOT NULL DEFAULT 0',
        );
      }
    }
    if (from < 29) {
      // 视频入库（2026-10-25）：photo_meta 加 kind 列（'image'|'video'）。
      if (!_hasCol(db, 'photo_meta', 'kind',
          expectedType: 'TEXT', expectedNotNull: true)) {
        db.execute(
          "ALTER TABLE photo_meta ADD COLUMN kind TEXT NOT NULL DEFAULT 'image'",
        );
      }
    }
    if (from < 30) {
      // 视频时长（2026-10-27）：photo_meta 加 duration_ms 列（视频时长毫秒，照片恒 null）。
      if (!_hasCol(db, 'photo_meta', 'duration_ms',
          expectedType: 'INTEGER', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN duration_ms INTEGER');
      }
    }
    if (from < 31) {
      // 簇名溯源（2026-11-10）：cluster 加 name_src 列（'auto'=系统命名 /
      // 'user'=用户手动命名）。旧行默认 'auto'——保守策略：无法区分既有名字
      // 来源，一律当系统名处理；只有从现在起的 rename 才标记 'user'。
      if (!_hasCol(db, 'cluster', 'name_src',
          expectedType: 'TEXT', expectedNotNull: true)) {
        db.execute(
          "ALTER TABLE cluster ADD COLUMN name_src TEXT NOT NULL DEFAULT 'auto'",
        );
      }
    }
    if (from < 32) {
      // 墓碑来源（2026-11-11）：旧 deleted=2 墓碑无法反推出处，统一按
      // 用户隐藏回填（宁可不自动复活，也不放回用户明确隐藏的照片）。
      // 与 photo_meta_dao.dart:_ensureDeletedReasonColumn 懒建路径双写：
      // 两路列形状/回填语义必须一致，锁在 migration_v32_test.dart。
      // 幂等 ALTER + WHERE deleted=2 守卫：二次升级不改已标注的行。
      if (!_hasCol(db, 'photo_meta', 'deleted_reason',
          expectedType: 'TEXT', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN deleted_reason TEXT');
      }
      db.execute(
        "UPDATE photo_meta SET deleted_reason = 'user' "
        'WHERE deleted = 2 AND deleted_reason IS NULL',
      );
      // C2 #30：时钟守卫表随 v32 正式建表；CREATE IF NOT EXISTS 幂等，
      // 老库升级与新库首次建表共用这一条 DDL。
      db.execute('CREATE TABLE IF NOT EXISTS clock_guard(-- v32 正式迁移\n'
          'id INTEGER PRIMARY KEY CHECK (id = 1), '
          'last_seen_ms INTEGER NOT NULL)');
    }
    if (from < 33) {
      // b3-cluster-radius-gate：cluster 表补逐簇嵌入模型指纹列。
      // 空串=旧行未知/未重聚，首次全量重聚后写实（真值源=照片侧模型常量+
      // 域前缀+向量长度）。增量指派据此拒绝跨模型向量混入。
      // 幂等 ALTER + _hasCol 守卫，二次升级不改已存在的列。
      if (!_hasCol(db, 'cluster', 'embed_fp',
          expectedType: 'TEXT', expectedNotNull: true)) {
        db.execute(
          "ALTER TABLE cluster ADD COLUMN embed_fp TEXT NOT NULL DEFAULT ''",
        );
      }
    }
    if (from < 34) {
      // 批 C 重扫索引：photo_meta 补 (asset.fileSize, DATE_MODIFIED 秒)
      // 指纹列。NULL=未指纹化；升级零回填（不跑全文件 pass），下一次
      // 全量扫描逐页懒写。两列幂等 ALTER + _hasCol 类型/NOT NULL 守卫，
      // 伪造列（如 TEXT）抛错→整体事务回滚 user_version 仍为 33。
      // 禁止 UPDATE 回填：现库所有行必须保持 NULL 等懒扫描。
      if (!_hasCol(db, 'photo_meta', 'fp_size',
          expectedType: 'INTEGER', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN fp_size INTEGER');
      }
      if (!_hasCol(db, 'photo_meta', 'fp_mtime',
          expectedType: 'INTEGER', expectedNotNull: false)) {
        db.execute('ALTER TABLE photo_meta ADD COLUMN fp_mtime INTEGER');
      }
    }
    if (from < 35) {
      // 用户拆分/合并标记：常量默认值 0，既有行立刻读到 0，零回填。
      // 伪造列类型或 NOT NULL 不符由 _hasCol 拦下 → 整事务回滚停 34。
      if (!_hasCol(db, 'person', 'user_touched',
          expectedType: 'INTEGER', expectedNotNull: true)) {
        db.execute('ALTER TABLE person ADD COLUMN user_touched INTEGER NOT NULL DEFAULT 0');
      }
    }
    if (from < 36) {
      // E3/S14（2026-11-26）：退役四张自建立起无写入口的死表（v2 text_vec/
      // v3 rerank_cache/v5 text_block_vec+idx_tbv_photo/v12 cluster_label_vec）。
      // 不保留任何一张给 v35 及更早的包——其检索每次执行
      // db.clusterLabelVec.loadAll()，打开 v36 库会报 no such table；只有
      // debug 降级安装能走到（Android 禁止 release 降级）。DROP IF EXISTS 幂等。
      db.execute('DROP TABLE IF EXISTS text_vec');
      db.execute('DROP TABLE IF EXISTS rerank_cache');
      db.execute('DROP INDEX IF EXISTS idx_tbv_photo');
      db.execute('DROP TABLE IF EXISTS text_block_vec');
      db.execute('DROP TABLE IF EXISTS cluster_label_vec');
    }
  }

  /// PRAGMA table_info 惯用守卫：表列存在与否（迁移幂等 ALTER 前置）。
  /// #152：可选验证列类型与 NOT NULL 约束（防 ALTER 成功但类型错）。
  static bool _hasCol(Database db, String table, String col,
      {String? expectedType, bool? expectedNotNull}) {
    final rows = db.select('PRAGMA table_info($table)');
    Map<String, Object?>? target;
    for (final r in rows) {
      if (r['name'] == col) {
        target = r;
        break;
      }
    }
    if (target == null) return false;
    // #152：若指定 expectedType/expectedNotNull，验证之（不匹配=列存在但约束错）。
    if (expectedType != null && target['type'] != expectedType) {
      throw StateError('列 $table.$col 类型错：期望 $expectedType，实际 ${target['type']}');
    }
    if (expectedNotNull != null) {
      final notNull = target['notnull'] == 1;
      if (notNull != expectedNotNull) {
        throw StateError('列 $table.$col 的 NOT NULL 约束与迁移要求不一致');
      }
    }
    return true;
  }

  /// v1（S1）：图片元数据主表，字段对齐 P0 out/manifest.csv + exif.csv 口径。
  ///
  /// sha256 为普通索引而非唯一约束：同内容不同资产（如 Alipay 重复对）
  /// 各占一行，内容级去重在应用层按 sha256 查询完成（引用既有缩略图/向量）。
  static const String _schemaV1 = '''
CREATE TABLE IF NOT EXISTS photo_meta (
  id          TEXT PRIMARY KEY,          -- AssetEntity.id
  path        TEXT NOT NULL,
  dir_name    TEXT,                      -- P0 manifest dir_name 口径
  sha256      TEXT NOT NULL,
  thumb_path  TEXT,
  phash       INTEGER,                   -- 64bit 感知哈希
  exif_time   INTEGER,                   -- epoch 毫秒（UTC）
  time_source TEXT NOT NULL DEFAULT 'none',
  gps_lat     REAL,
  gps_lng     REAL,
  width       INTEGER NOT NULL DEFAULT 0,
  height      INTEGER NOT NULL DEFAULT 0,
  orientation INTEGER,
  modality    TEXT NOT NULL,             -- photo/screenshot/document
  vis_vec_id  TEXT,                      -- S2 起
  txt_vec_id  TEXT,                      -- S2 起
  deleted     INTEGER NOT NULL DEFAULT 0,
  created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_photo_meta_sha ON photo_meta(sha256);
CREATE INDEX IF NOT EXISTS idx_photo_meta_dir ON photo_meta(dir_name);
''';

  /// v2（S2）：向量表，visual/text 同构。BLOB = float32 小端 dim×4 字节。
  /// model 冗余记录：换模型（dim/版本变化）时全量重建判断依据。
  static const String _schemaV2 = '''
CREATE TABLE IF NOT EXISTS visual_vec (
  photo_id   TEXT PRIMARY KEY,
  vec        BLOB NOT NULL,
  dim        INTEGER NOT NULL,
  model      TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
''';

  /// v4（S4a）：OCR 结果表。status: done | pending_long_image | failed |
  /// imported（轨 A P0 导入）。density 为 P0 boxes_area_pct 口径。
  static const String _schemaV4 = '''
CREATE TABLE IF NOT EXISTS ocr_meta (
  photo_id   TEXT PRIMARY KEY,
  text       TEXT NOT NULL DEFAULT '',
  density    REAL NOT NULL DEFAULT 0,
  n_blocks   INTEGER NOT NULL DEFAULT 0,
  status     TEXT NOT NULL DEFAULT 'done',
  source     TEXT NOT NULL DEFAULT 'mlkit',
  created_at INTEGER NOT NULL
);
''';

  /// v6（S4c）：贪心聚类结果。centroid BLOB float32；named=0 待 S4d。
  /// name_src 为 v31 对齐补列（MD-b3residual-b）：新装 DDL 与迁移终态一致，
  /// ALTER 守卫 _hasCol 幂等，零迁移风险。
  /// embed_fp 为 v33 补列（b3-cluster-radius-gate）：逐簇嵌入模型指纹，
  /// 空串=旧行未知/未重聚，首次全量重聚后写实。
  static const String _schemaV6 = '''
CREATE TABLE IF NOT EXISTS cluster (
  cluster_id TEXT PRIMARY KEY,
  name       TEXT,
  size       INTEGER NOT NULL,
  centroid   BLOB NOT NULL,
  named      INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  name_src   TEXT NOT NULL DEFAULT 'auto',
  embed_fp   TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS photo_cluster (
  photo_id  TEXT PRIMARY KEY,
  cluster_id TEXT NOT NULL,
  dist      REAL NOT NULL
);
''';

  /// v7（S5）：事件（48h 切分）+ 旅行聚合（B2）。
  static const String _schemaV7 = '''
CREATE TABLE IF NOT EXISTS event (
  event_key  TEXT PRIMARY KEY,
  cluster_id TEXT NOT NULL,
  name       TEXT,
  category   TEXT NOT NULL DEFAULT '其他',
  n          INTEGER NOT NULL,
  start_t    INTEGER NOT NULL,
  end_t      INTEGER NOT NULL,
  span_h     REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS photo_event (
  photo_id  TEXT PRIMARY KEY,
  event_key TEXT NOT NULL,
  time_src  TEXT NOT NULL DEFAULT 'exif'
);
CREATE TABLE IF NOT EXISTS travel (
  travel_id TEXT PRIMARY KEY,
  name      TEXT NOT NULL,
  n         INTEGER NOT NULL,
  start_t   INTEGER NOT NULL,
  end_t     INTEGER NOT NULL,
  member_event_keys TEXT NOT NULL
);
''';

  /// v8（S5/B3）：三级实体索引（L1 旅行/L2 事件/L3 簇兜底）。
  /// idx_hash 变更时全量重建（P0 内容 hash 失效口径）。
  static const String _schemaV8 = '''
CREATE TABLE IF NOT EXISTS event_index (
  key       TEXT PRIMARY KEY,
  type      TEXT NOT NULL,
  name      TEXT NOT NULL,
  text      TEXT NOT NULL,
  n_photos  INTEGER NOT NULL,
  start_t   INTEGER,
  end_t     INTEGER,
  vec       BLOB NOT NULL,
  idx_hash  TEXT NOT NULL
);
''';

  /// v10（B9）：事前合并层产物（P0 dedup_stage1/stage2.json 的端侧
  /// 持久化形态）。stage='s1'（dHash≤8 像素级，embed 消费）或
  /// 's2'（cos≥0.95 语义级 ∪ s1，OCR/文本向量消费）。member→keep 一行
  /// 一映射；keep 自身不在表内（不是自己的 skip）。
  static const String _schemaV10 = '''
CREATE TABLE IF NOT EXISTS dedup_merge (
  member_id  TEXT PRIMARY KEY,
  keep_id    TEXT NOT NULL,
  stage      TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_dedup_merge_keep ON dedup_merge(keep_id);
''';

  /// v12（检索 v18）：OCR 文本块向量 v3 空间（text-embedding-v3——
  /// 文档子类区分大幅优于 doubao，P0 同池评估课表 21/29/40 名→0/1/2
  /// 名）；簇名 v3 向量（标签通道，name 内容 hash 失效重建——170 簇
  /// 标签名是 LLM 语义浓缩，族查询召回强于内容通道）。
  static const String _schemaV12 = '''
CREATE TABLE IF NOT EXISTS text_block_vec3 (
  block_id  TEXT PRIMARY KEY,
  photo_id  TEXT NOT NULL,
  vec       BLOB NOT NULL,
  dim       INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_tbv3_photo ON text_block_vec3(photo_id);
''';

  /// v13（簇链移植一期）：图片标签表。main_tag 0-7 八类锚文本（P0 tag_fusion_v2
  /// 映射表移植）；raw_tags 为 danbooru FC 原始标签 [[tag, score], ...]（四级
  /// 命名 L3 实物簇判据消费）；quality 为 meta_photo 质量分（低于阈值可降权）。
  static const String _schemaV13 = '''
CREATE TABLE IF NOT EXISTS photo_tag (
  photo_id   TEXT PRIMARY KEY,
  main_tag   INTEGER NOT NULL DEFAULT 7,
  sub_tags   TEXT NOT NULL DEFAULT '[]',
  scores     TEXT NOT NULL DEFAULT '[]',
  raw_tags   TEXT NOT NULL DEFAULT '[]',
  quality    REAL NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_photo_tag_main ON photo_tag(main_tag);
''';

  /// v14（enrich 模式）：OCR 全文向量表（1024 维，enrich 服务返回）。
  static const String _schemaV14 = '''
CREATE TABLE IF NOT EXISTS ocr_full_vec (
  photo_id   TEXT PRIMARY KEY,
  vec        BLOB NOT NULL,
  created_at INTEGER NOT NULL
);
''';

  /// v20（SO 载体分流）：目录路由缓存（第 0.5 层）。dir_name →
  /// (route, conf, src)；route='' 表示 pass（conf<0.85 未生效，仍落库
  /// 防同名目录反复查询 SO）。
  static const String _schemaV20 = '''
CREATE TABLE IF NOT EXISTS dir_route (
  dir_name TEXT PRIMARY KEY,
  route    TEXT NOT NULL,
  conf     REAL NOT NULL,
  src      TEXT NOT NULL
);
''';

  /// v22（M6 agent）：用户资产三表。user_tag 与 photo_tag 分表——
  /// photo_tag 是管线派生（聚类重建/换模迁移整表重算），用户标注不能
  /// 混入；读写全走 UserAlbumDao（spec §3.3/§3.4）。
  static const String _schemaV22 = '''
CREATE TABLE IF NOT EXISTS user_album (
  album_id   TEXT PRIMARY KEY,
  name       TEXT NOT NULL UNIQUE,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS album_photo (
  album_id  TEXT NOT NULL,
  photo_id  TEXT NOT NULL,
  added_at  INTEGER NOT NULL,
  PRIMARY KEY (album_id, photo_id)
);
CREATE TABLE IF NOT EXISTS user_tag (
  photo_id   TEXT NOT NULL,
  tag        TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (photo_id, tag)
);
CREATE INDEX IF NOT EXISTS idx_user_tag_tag ON user_tag(tag);
''';

  /// v23（M6 批次五）：agent 会话。data = {"entries":[...],"history":[...]}
  /// 整体 JSON（_truncate 封顶 20 条，单会话 10-100KB 量级，整读整写）。
  static const String _schemaV23 = '''
CREATE TABLE IF NOT EXISTS agent_session (
  id         TEXT PRIMARY KEY,
  title      TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  data       TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_agent_session_updated
  ON agent_session(updated_at);
''';

  /// v25（agent_memory v1）：KV 表，存储用户忽略的清理方向指纹。
  /// key = 'ignored:' + sha1(sorted(photoIds).join(',')).substring(0, 8)
  /// value = proposal.reason 截断 60 字符
  static const String _schemaV25 = '''
CREATE TABLE IF NOT EXISTS agent_memory (
  key        TEXT PRIMARY KEY,
  value      TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_agent_memory_updated
  ON agent_memory(updated_at);
''';

  /// v26（人脸识别，2026-10-18）：人脸三表。
  static const String _schemaV26 = '''
CREATE TABLE IF NOT EXISTS face_meta (
  photo_id   TEXT PRIMARY KEY,
  status     TEXT NOT NULL DEFAULT 'done',
  n_faces    INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS face (
  id           TEXT PRIMARY KEY,
  photo_id     TEXT NOT NULL,
  person_id    TEXT NOT NULL,
  vec          BLOB NOT NULL,
  score        REAL NOT NULL DEFAULT 0,
  x1 REAL NOT NULL DEFAULT 0, y1 REAL NOT NULL DEFAULT 0,
  x2 REAL NOT NULL DEFAULT 0, y2 REAL NOT NULL DEFAULT 0,
  aligned_path TEXT,
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_face_person ON face(person_id);
CREATE INDEX IF NOT EXISTS idx_face_photo ON face(photo_id);
CREATE TABLE IF NOT EXISTS person (
  id            TEXT PRIMARY KEY,
  name          TEXT,
  centroid      BLOB NOT NULL,
  size          INTEGER NOT NULL DEFAULT 0,
  cover_face_id TEXT,
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL,
  user_touched  INTEGER NOT NULL DEFAULT 0
);
''';

  void close() => db.close();
}
