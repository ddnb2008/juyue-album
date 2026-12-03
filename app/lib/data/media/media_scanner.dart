import 'dart:io' show File;

import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, visibleForTesting;
import 'package:photo_manager/photo_manager.dart' hide PermissionState;

import '../../core/db/app_database.dart';
import '../../domain/photo_meta.dart';
import 'preprocessor.dart';

/// 移除量熔断：单轮缺席墓碑数不得超过活照片的 15%，超过视为枚举故障
/// （权限被撤 / MediaStore 短暂不可用 / 插件异常被吞）→ 不改任一行。
/// 纯函数，供全量扫描与增量同步共用。
bool shouldFuseMassRemoval({required int liveCount, required int removedCount}) {
  if (removedCount <= 0) return false;
  if (liveCount <= 0) return true; // 无从判断 → 保守不改
  return removedCount > liveCount * 0.15; // 与增量路径同一口径
}

/// ponytail: 只做 (size,mtime) 二元组；不做内容哈希缓存/不追 sub-second 时间。
/// 升级路径：若秒级 mtime 造成不可接受的漏检，改用 MediaStore 版本列或
/// 内容 hash 二级缓存，届时以新 fp 列版本做一次性失效。
/// 一行回滚：false 时所有资产走原 process/processVideo 全量路径。
const bool kScanFingerprintEnabled = true;

typedef ScanFingerprint = ({int size, int mtimeSec});

/// 无指纹（通道异常 / size<=0 / mtime null 或 <=0）→ null → 调用方走全量路径。
/// 平台通道瞬态失败宁可全量，绝不误跳。
Future<ScanFingerprint?> readScanFingerprint(AssetEntity asset) async {
  try {
    final size = await asset.fileSize;
    final mtime = asset.modifiedDateSecond;
    if (size <= 0 || mtime == null || mtime <= 0) return null;
    return (size: size, mtimeSec: mtime);
  } catch (_) {
    return null;
  }
}

/// 纯函数：NULL 指纹列（未指纹化）永不命中。
bool scanFingerprintMatches(
  ({int? size, int? mtimeSec})? stored,
  ScanFingerprint now,
) =>
    stored?.size == now.size && stored?.mtimeSec == now.mtimeSec;

/// MediaStore 全量/增量扫描编排（细化 §0.1 / §0.2）。
///
/// 运行于主 isolate：分页遍历与 [Preprocessor.process] 内的平台通道调用
/// （originBytes/compress）必须留在 root isolate；重计算（sha/EXIF/DCT）
/// 由 preprocessor 经 [Isolate.run] 下放。
///
/// 事务策略：每页（100 项）一个事务批量 upsert——中途杀进程最多回滚当前页，
/// 已入库页保留（重扫幂等：内容未变时复用缩略图/pHash）。
class MediaScanner {
  MediaScanner({required this.db, required this.preprocessor});

  final AppDatabase db;
  final Preprocessor preprocessor;

  /// 页提交 id 流（Q0 批级流式 enrich）：不改 fullScan 签名，由摄入控制器
  /// 在每次扫描前挂上；只在页事务提交后同步调用，绝不读半截缩略图。
  /// null=无消费者（既有测试/独立调用语义不变）。
  void Function(List<String> ids)? onCommittedIds;

  static const int _pageSize = 100;

  /// 页内并发度：平台通道（originBytes）与 isolate 重计算流水线化。
  /// 再大对平台通道无增益反而抢主线程。
  static const int _concurrency = 8;

  /// 全量扫描：遍历所有图片资产，逐页处理并 upsert，最后软删缺席资产。
  /// [onProgress] 每完成一批（并发组）回调 (已完成数, 总数)。
  /// [onPageCommit] 每页落库后回调（渐进可见：controller 层 bump
  /// libraryVersion 让照片网格逐页出现，不等全库扫完）。
  /// [isCancelled] 可选取消钩子：每个并发批（≤[_concurrency] 张）完成后与
  /// 每页边界调用；返回 true → 停止取后续批/页，正常返回已处理部分
  /// （绝不在单张处理中途硬断——半行残行=红线）。取消时不做缺席软删
  /// （seen 不完整，markAbsent 会误删未扫资产）。
  /// [forceAbsent] 用户显式确认缺席属实后仅绕过缺席量熔断（对抗审查 S7，
  /// 2026-11-10）：一旦「真删除超 15%」，熔断把两条对账路径（全量+增量）
  /// 同时永久把守，用户没有任何出口。它绝不绕过本轮枚举可信度验证。
  ///
  /// 并发策略（2026-09-13 扫描提速）：页内资产并发处理（有界并发
  /// [_concurrency]）——process 的重计算段（sha/EXIF/DCT/旋转）本就在
  /// Isolate.run 下放，主 isolate 只承担平台通道调用（originBytes/
  /// compress）与文件 IO，await 交错天然流水线化。旧版串行 await 把
  /// 平台通道等待全部串行浪费（500 张 1s+/张 ≈ 10 分钟的根因）。
  /// 页事务语义保留：一页全部完成后一个事务批量 upsert。
  Future<ScanResult> fullScan({
    void Function(int done, int total)? onProgress,
    void Function(int committed)? onPageCommit,
    bool Function()? isCancelled,
    bool forceAbsent = false,
  }) async {
    // 本轮唯一一次全量枚举：资产列表与可信度判据同源，避免事后二次读取
    // 同一退化源（读两次结果一致不代表枚举完整）。覆写 fetchAllAssets 的
    // 旧测试 fake 无平台通道判据，默认按可信处理，保持历史夹具语义。
    _lastEnumerationTrustworthy = true;
    final assets = await fetchAllAssets();
    final total = assets.length;
    final seen = <String>{};
    var done = 0;
    var skipped = 0;
    var unchanged = 0;
    var cancelled = false;

    for (var page = 0; page * _pageSize < assets.length; page++) {
      final slice = assets
          .skip(page * _pageSize)
          .take(_pageSize)
          .toList(growable: false);
      // 页开始一次性取本页存储指纹（thumb_path 同一次 SELECT 带出）。
      // 开关关闭时既不查库也不读 fileSize：一行回滚到旧全量路径。
      // ponytail: kDebugMode 分支仅为 §10.1 页级计时探针；release 不取时钟。
      final storedFp = kScanFingerprintEnabled
          ? db.photoMeta.loadScanFingerprints(slice.map((a) => a.id))
          : <String, ({int? size, int? mtimeSec, String? thumbPath})>{};
      var fpReadMicros = 0;
      var processMicros = 0;
      var pageHits = 0;
      // T7 连续流：页内 [_concurrency] 个 worker 持续消费，每完成一张即刻
      // 单行事务落库+入队 enrich，不等整批 join——快张先走、慢张不阻塞。
      var nextIndex = 0;
      // T4（c06）：指纹命中的元数据写攒到页尾一次事务；真新照片（指纹
      // miss、process 产出 meta）保持逐张早提交，首见速度不变。
      final pendingHits = <String, ScanFingerprint>{};
      Future<void> worker() async {
        while (!cancelled) {
          final idx = nextIndex++;
          if (idx >= slice.length) return;
          final asset = slice[idx];
          final id = asset.id;
          // 取消检查点③：每张分派前。
          if (isCancelled?.call() ?? false) {
            cancelled = true;
            return;
          }
          ScanFingerprint? fp;
          if (kScanFingerprintEnabled) {
            final t =
                kDebugMode ? DateTime.now().microsecondsSinceEpoch : 0;
            fp = await readScanFingerprint(asset);
            if (kDebugMode) {
              fpReadMicros += DateTime.now().microsecondsSinceEpoch - t;
            }
          }
          final stored = storedFp[id];
          // 判定矩阵（design §3.4，唯一分派点）：
          // 无 DB 行 / deleted!=0 / fp NULL → 全量 + 写 fp；
          // size 或 mtime 变（外部编辑 / 重拷更新 mtime）→ 全量 + 覆写 fp；
          // size+mtime 同且 thumb 文件在 → 跳过 process，只记 unchanged +
          //   写回同值 fp（幂等）；
          // size+mtime 同但 thumb 缺 → 全量重建（#163，防清缓存后永久空白）；
          // fileSize<=0 / mtime null 或 0 / 通道抛错（readScanFingerprint
          //   返 null）→ 全量、不写 fp；
          // kScanFingerprintEnabled=false → 全部全量（回滚态）。
          if (fp != null &&
              stored != null &&
              scanFingerprintMatches(
                  (size: stored.size, mtimeSec: stored.mtimeSec), fp) &&
              stored.thumbPath != null &&
              File(stored.thumbPath!).existsSync()) {
            // 指纹命中：幂等写回同值 fp 攒到页尾合批事务；入队同样延后，
            // 保证消费者只会看到已提交的 id（已 done 的跳过 id 不虚计 Q）。
            pendingHits[id] = fp;
            pageHits++;
            unchanged++;
            seen.add(id);
            done++;
            onProgress?.call(done, total);
            // 继续处理下一个资产，不退出 worker
            continue;
          }
          try {
            final t =
                kDebugMode ? DateTime.now().microsecondsSinceEpoch : 0;
            final type = asset.type;
            final m = type == AssetType.video
                ? await preprocessor.processVideo(asset)
                : await preprocessor.process(asset);
            if (kDebugMode) {
              processMicros += DateTime.now().microsecondsSinceEpoch - t;
            }
            // 硬失败两形态同形处理：抛异常 与 processVideo 契约的
            // null-return（extractor 未注入 / getMediaUrl 空 / 解码异常）
            // 都绝不写 fp——否则已有行+thumb 的旧视频下一轮 (size,mtime)
            // 命中短路，永久跳过重试（design §3.3.4/§5 下次全量兜底）。
            if (m == null) {
              // 硬失败：不计入 committed/enqueue，但 IS in seen + skipped++。
              skipped++;
              seen.add(id);
              done++;
              onProgress?.call(done, total);
              // 继续处理下一个资产，不退出 worker
              continue;
            }
            // 成功：单行事务落库 + 即刻入队 enrich。
            _upsertAll(<PhotoMeta>[m], fps: fp != null ? {id: fp} : const {});
            seen.add(id);
            onCommittedIds?.call(<String>[id]);
            done++;
            onProgress?.call(done, total);
          } catch (_) {
            // 单项失败（读字节/解码）：不计入 committed/enqueue，但 IS in
            // seen + skipped++，不中断整体；硬失败不写指纹。
            skipped++;
            seen.add(id);
            done++;
            onProgress?.call(done, total);
          }
        }
      }

      // 启动恰好 [_concurrency] 个 worker 持续消费本页 slice。
      await Future.wait(List.generate(
          _concurrency < slice.length ? _concurrency : slice.length,
          (_) => worker()));
      // 页安全点：只有本页全部 worker 正常结束（未取消）才落命中批；
      // 取消时丢弃整批，绝不写半页、绝不误标 absent。
      if (!cancelled && pendingHits.isNotEmpty) {
        _upsertAll(const [], fps: pendingHits);
        onCommittedIds?.call(pendingHits.keys.toList(growable: false));
      }
      // §10.1 探针：页级累计耗时（仅 debug），用于判定 fileSize 通道是否
      // 成为新瓶颈；release 零开销。
      if (kDebugMode) {
        debugPrint('[scan-fp] page=$page assets=${slice.length} hits=$pageHits '
            'fpReadMs=${(fpReadMicros / 1000).toStringAsFixed(1)} '
            'processMs=${(processMicros / 1000).toStringAsFixed(1)}');
      }
      // 渐进可见：每页落库即通知（首扫时用户 1-2 秒内看到照片逐页出现，
      // 而非盯着空库等全程扫完）。
      onPageCommit?.call(seen.length);
      // 取消检查点④：每页边界。
      if (cancelled || (isCancelled?.call() ?? false)) {
        cancelled = true;
        break;
      }
    }


    // 取消时 seen 不完整，跳过缺席软删（否则误删未扫资产=红线）。
    var removed = 0;
    var fused = false;
    var missingCountShown = 0;
    var partialEnumeration = false;
    if (!cancelled) {
      // 枚举可信度门：分页欠枚举/重复 ID 不够，还要拿 DB 里已拥有的活
      // 照片交叉对账——权限被撤或受限范围时，系统自报总数与分页结果会
      // 一致地退化成空（同一退化源读两次不能自证完整）。
      partialEnumeration = !enumerationTrustworthy(seen);
      // 熔断（E04）：即使分页形态完整，枚举故障（权限被撤/MediaStore
      // 退化/插件异常被吞）仍会让 seen 剧烈缩水，直接 markAbsent 会把整库
      // 活照片误落 deleted=2 墓碑（不进回收站、不可恢复）。先单趟 listAll
      // 数缺席量，超 15% → 整轮不改。
      final live = db.photoMeta.listAll();
      final missingCount = live.where((m) => !seen.contains(m.id)).length;
      if (!partialEnumeration &&
          !forceAbsent &&
          shouldFuseMassRemoval(
              liveCount: live.length, removedCount: missingCount)) {
        fused = true;
        missingCountShown = missingCount;
        debugPrint(
            '[ingest] FUSE: 全量扫描缺席熔断 missing=$missingCount live=${live.length} > 15%, skip（疑似枚举故障）');
      } else if (!partialEnumeration && missingCount > 0) {
        removed = db.photoMeta.markAbsent(seen);
      }
    }
    return ScanResult(
      processed: done - skipped - unchanged,
      skipped: skipped,
      removed: removed,
      cancelled: cancelled,
      fused: fused,
      fusedMissingCount: missingCountShown,
      partialEnumeration: partialEnumeration,
      cancelCause: cancelled ? ScanCancelCause.interrupted : null,
      unchanged: unchanged,
    );
  }

  /// 增量同步：只处理 [ids] 中的资产（ChangeNotify 事件或计数差异定位）。
  /// 不做软删（缺席推断需要全量上下文，由 [fullScan] 完成）。
  /// [onCommit] 每张成功落库后回调（传累计已入库数；渐进可见：对齐
  /// [fullScan] 的 onPageCommit 惯例，controller 层按批 bump libraryVersion）。
  /// 返回成功入库数。
  Future<int> syncAssetsByIds(Iterable<String> ids,
      {void Function(int committed)? onCommit}) async {
    var ok = 0;
    for (final id in ids) {
      final asset = await AssetEntity.fromId(id);
      if (asset == null) continue;
      try {
        final meta = asset.type == AssetType.video
            ? await preprocessor.processVideo(asset)
            : await preprocessor.process(asset);
        if (meta != null) {
          _upsertAll([meta]);
          ok++;
          onCommit?.call(ok);
        }
      } catch (_) {
        // 单项失败跳过，等待下次全量扫描兜底。
      }
    }
    return ok;
  }

  /// 外部减量墓碑（D1）：委托 DAO tombstoneMissing。
  int tombstoneMissing(Iterable<String> ids) =>
      db.photoMeta.tombstoneMissing(ids);

  /// 墓碑复活（Task 7）：委托 DAO revive。
  int reviveMissing(Iterable<String> ids) => db.photoMeta.revive(ids);

  /// MediaStore 与 DB 的差集（ChangeNotify 只发信号不带明细时的兜底路径）：
  /// 返回 (需入库的新增 id, 缺席 id, store 全量 id)。
  /// 同一趟枚举的 [enumerationTrustworthy] 由调用方一并读取：仓库里大量
  /// 测试替身覆写本方法返回三元组，改签名会无谓打断它们。
  Future<(Set<String>, Set<String>, Set<String>)> diffAgainstStoreWithIds() async {
    final assets = await fetchAllAssets();
    final storeIds = assets.map((a) => a.id).toSet();
    final dbIds = db.photoMeta.allIds();
    return (storeIds.difference(dbIds), dbIds.difference(storeIds), storeIds);
  }

  /// 拉取全部图片资产（分页聚合；needTitle 供 modality 启发式用文件名）。
  ///
  /// 数量漂移分两类：数量偏少/非末页短页/重复 ID = 欠枚举（残缺，禁对账）；
  /// out 比自报总数多 = 扫描期间有新图入库（超枚举，属良性正常波动）。
  /// 欠枚举时再读一次 assetCountAsync：总数若已变化就按新总数重枚举一次，
  /// 避免 40 秒扫描里一次正常的相册变动被误报成 error。
  ///
  /// 2026-10-09 ⑪场景B 根因修复：FilterOptionGroup.createTimeCond 默认
  /// DateTimeCond.def() 把 max 烤成构造时刻的 now，_filterOptions 是
  /// static final（进程首次访问时构造一次）→ 进程启动后新增照片的
  /// date_added 超过该天花板，被原生 where 滤掉，增量 diff 恒空。
  /// 每次调用 updateDateToNow() 返回 max=当前时刻的新组，min 仍为 epoch、
  /// updateTimeCond ignore=true 不受影响。
  @visibleForTesting
  Future<List<AssetEntity>> fetchAllAssets() async {
    var pass = await _enumerateAllAssets();
    if (pass.underEnumeration && pass.album != null) {
      // 数量漂移（扫描期间有新拍/删除）：复读一次系统自报总数；确已变化
      // 就按新总数重枚举一次，而不是把正常的相册变动报成扫描失败。
      final currentCount = await pass.album!.assetCountAsync;
      if (currentCount != pass.expected) {
        pass = await _enumerateAllAssets();
      }
    }
    _lastEnumerationTrustworthy = !pass.underEnumeration;
    return pass.assets;
  }

  /// 单趟分页枚举。overEnumeration（out 比自报总数多）= 扫描期间新增照片，
  /// 属良性；只有欠枚举才令 seen 不完整。
  Future<({
    List<AssetEntity> assets,
    bool underEnumeration,
    int expected,
    AssetPathEntity? album,
  })> _enumerateAllAssets() async {
    final albums = await PhotoManager.getAssetPathList(
      type: RequestType.common, // image + video (F3 视频入库，2026-10-25)
      onlyAll: true,
      filterOption: _filterOptions.updateDateToNow(),
    );
    if (albums.isEmpty) {
      // 目录列表被权限/插件退化成空，不能当「系统相册确实零张」：再用全局
      // 同过滤条件计数独立对账；计数非零或查询失败都判欠枚举，禁止对账。
      var globalCount = -1;
      try {
        globalCount = await PhotoManager.getAssetCount(
          type: RequestType.common,
          filterOption: _filterOptions.updateDateToNow(),
        );
      } catch (_) {
        // 查询失败也判欠枚举（globalCount 保持 -1）。
      }
      final underEnumeration = globalCount != 0;
      debugPrint('[ingest] fetchAllAssets albums=empty global=$globalCount '
          'partial=$underEnumeration');
      return (
        assets: const <AssetEntity>[],
        underEnumeration: underEnumeration,
        expected: 0,
        album: null,
      );
    }
    final album = albums.first;
    final expected = await album.assetCountAsync;
    final out = <AssetEntity>[];
    var shortPageBeforeEnd = false;
    for (var page = 0; page * _pageSize < expected; page++) {
      final batch = await album.getAssetListPaged(page: page, size: _pageSize);
      out.addAll(batch);
      if (batch.length < _pageSize) {
        // 末页短页合法；后面还有页却短页 = 分页中途断了。
        if ((page + 1) * _pageSize < expected) shortPageBeforeEnd = true;
        break;
      }
      // ANR 修复（2026-11-22）：页间让出一帧，避免 26 页连续平台通道调用
      // 阻塞主 isolate 导致输入事件排队。26 页 × 16ms ≈ 0.4s 总开销，可接受。
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    final ids = <String>{for (final a in out) a.id};
    // 欠枚举判据：数量少于系统自报总数、非末页短页、重复 ID。
    // out.length > expected = 扫描期间新增照片（超枚举），seen 更完整，可信。
    final underEnumeration = shortPageBeforeEnd ||
        out.length < expected ||
        ids.length != out.length;
    debugPrint('[ingest] fetchAllAssets total=$expected fetched=${out.length} '
        'unique=${ids.length} partial=$underEnumeration');
    return (
      assets: out,
      underEnumeration: underEnumeration,
      expected: expected,
      album: album,
    );
  }

  /// 最近一次 [fetchAllAssets] 是否可信。真身分页枚举写入；只覆写资产列表
  /// 的旧测试 fake 保留默认 true，避免把历史夹具误判为残缺枚举。
  bool _lastEnumerationTrustworthy = true;

  /// 本轮枚举是否可信（含 DB 真相交叉核对）。增量对账在读差集后调用。
  /// 覆写差集方法的测试替身需自行实现本方法，缺省 true 保历史夹具语义。
  bool enumerationTrustworthy(Iterable<String> seen) {
    if (!_lastEnumerationTrustworthy) return false;
    final live = db.photoMeta.aliveIds();
    if (seen.isEmpty && live.isNotEmpty) return false;
    final seenSet = seen is Set<String> ? seen : seen.toSet();
    if (live.isNotEmpty && live.toSet().intersection(seenSet).isEmpty) {
      return false;
    }
    return true;
  }

  void _upsertAll(List<PhotoMeta> metas,
      {Map<String, ScanFingerprint> fps = const {}}) {
    if (metas.isEmpty && fps.isEmpty) return;
    db.db.execute('BEGIN');
    try {
      for (final m in metas) {
        db.photoMeta.upsert(m);
      }
      for (final entry in fps.entries) {
        db.photoMeta.writeScanFingerprint(
            entry.key, entry.value.size, entry.value.mtimeSec);
      }
      db.db.execute('COMMIT');
    } catch (_) {
      db.db.execute('ROLLBACK');
      rethrow;
    }
  }

  static final FilterOptionGroup _filterOptions = FilterOptionGroup(
    imageOption: const FilterOption(needTitle: true),
  );
}

/// 取消原因：扫描中途在安全点停下 vs 准备期就取消（一张未扫）。
enum ScanCancelCause { interrupted, cancelledBeforeStart }

/// 一次扫描的结果统计。
class ScanResult {
  const ScanResult({
    required this.processed,
    required this.skipped,
    required this.removed,
    this.cancelled = false,
    this.fused = false,
    this.fusedMissingCount = 0,
    this.partialEnumeration = false,
    this.cancelCause,
    this.unchanged = 0,
  });

  /// 本轮真正跑过 process/processVideo 且成功的张数（不含跳过/失败）。
  final int processed;
  final int skipped;
  final int removed;

  /// 指纹命中、整段跳过 process 的张数（仍计入 done/seen/onProgress）。
  final int unchanged;

  /// 本轮扫描是否因取消而在安全点停止（默认 false 保既有调用点兼容）。
  final bool cancelled;

  /// 本轮缺席量超阈值被熔断（权限被撤/MediaStore 退化）——数据保住了，
  /// 但「扫描完成」是假象，调用方必须落用户可见错误。
  final bool fused;

  /// 熔断时的实际缺席数（0=未熔断）。有它文案才能给出可核对的数量，
  /// 而不是把真删除含糊成「权限异常」（对抗审查 race/ingest 镜，2026-11-10）。
  final int fusedMissingCount;

  /// 本轮全量枚举不完整（欠枚举/重复 ID/与 DB 真相零交集）。
  /// 此时 seen 不可信：即使 forceAbsent 也不许 markAbsent，且必须落
  /// 用户可见 error 而非「完成」。
  final bool partialEnumeration;

  /// 取消原因（仅 cancelled=true 时有值）：区分中途停下与准备期就取消，
  /// 两者库完整度不同，状态条文案与 CTA 据此区分。
  final ScanCancelCause? cancelCause;
}

