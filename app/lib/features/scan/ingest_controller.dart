import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart' hide PermissionState;
import '../../core/platform/data_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/db/app_database.dart';
import '../../core/db/ocr_meta_dao.dart' show OcrRow;
import '../../data/media/media_scanner.dart';
import '../../data/media/preprocessor.dart';
import '../enrich/enrich_controller.dart'
    show StreamEnrichQueue, enrichControllerProvider, applyDedupMemberCopies;
import 'stream_dedup_gate.dart' show StreamDedupGate;
import '../../data/media/video_keyframe_extractor.dart';
import '../../domain/photo_meta.dart';
import '../pipeline/pipeline_controller.dart';
import 'permission_controller.dart';

/// 摄入阶段（相册页据此渲染进度卡/CTA）。
enum IngestPhase { idle, scanning, done, error }

/// 摄入状态（Riverpod 不可变快照）。
class IngestState {
  /// 上次进程在全量扫描中被杀（T7：OOM/滑杀/崩溃残留 scan_in_progress 标志）。
  /// 启动时置位驱动「上次扫描被中断/继续扫描」CTA；startFullScan 的全新
  /// state 构造自然清零（不需要 copyWith 显式清除）。
  final bool interrupted;

  /// DB/SP 启动探针是否都已落位。false=对账中：UI 只作中性呈现，绝不
  /// 猜「首次使用 / 库为空 / 已入库 0 张」（D-1 reconcile-before-render）。
  /// 默认 true：旧测试/替身构造的状态代表「已落位的业务快照」，
  /// 生产 build() 显式构造 reconciled:false 才进入中性首帧。
  final bool reconciled;

  const IngestState({
    this.phase = IngestPhase.idle,
    this.done = 0,
    this.total = 0,
    this.enumerating = false,
    this.startedAt,
    this.lastResult,
    this.error,
    this.lastIncrementalCount,
    this.hasLibrary,
    this.cancelRequested = false,
    this.syncing = false,
    this.incrementHint = false,
    this.interrupted = false,
    this.reconciled = true,
    this.streamEnqueued,
    this.streamEnriched,
    this.streamEnrichPending = false,
  });

  final IngestPhase phase;
  final int done;
  final int total;

  /// 扫描起点（速度/剩余估算用；idle 时 null）。
  final DateTime? startedAt;
  final ScanResult? lastResult;
  final String? error;

  /// 最近一次增量收录张数（null=从未；0=已收起；>0=待展示）。
  final int? lastIncrementalCount;

  /// DB 是否有照片（三态）：null=仍在查询、true=非空库、false=空库。
  /// 驱动首扫 banner 是否展示；可选字段，默认 null 保证既有测试构造不受影响。
  final bool? hasLibrary;

  /// 用户已请求取消当前扫描（SC1）：驱动「正在取消…」展示态。
  /// 仅在 scanning 时可置位；下次 startFullScan 重置 false。
  final bool cancelRequested;

  /// 增量同步进行中（该路不写 phase，靠本旗标自证，对齐全扫的 phase==scanning
  /// 语义）：_syncIncremental 入口置位、finally 复位。scanbar-ux T1d。
  final bool syncing;

  /// 2026-11-21：MediaStore 变更信号已到、防抖增量尚未消费。仅用于顶栏
  /// 刷新钮的「有新照片可收」小圆点；增量轮次结束后归零，忙碌态不展示。
  final bool incrementHint;

  /// 枚举期（全量扫描开跑到首个进度回调之间）：DB/缩略图初始化 + 相册
  /// 全表枚举期间 total 尚不可知，状态条显「正在读取相册清单…」而非
  /// 「正在入库 0/0」。phase 仍为 scanning，取消语义不变（04a9967）。
  /// 默认 false 保证既有测试/调用点构造的 scanning 快照仍走 N/M 文案。
  final bool enumerating;

  /// Q0 双轨进度（仅扫描会话内有效）：streamEnqueued=本轮已入队照片数
  /// （分母），streamEnriched=批级 worker 已成功处理数（分子，失败不计）。
  /// null=未启用批级队列（测试替身/增量路），状态条只显原有单轨。
  final int? streamEnqueued;
  final int? streamEnriched;

  /// Q0 B2r3：本轮扫描的批级 worker 至少成功 enrich 了一张照片。
  /// 扫后整轮据此对空 todo 放行一次全表 dedup1（跨页重复对只靠全表粗筛
  /// 兜住），管线在 dedup1 段消费清零；无流 enrich 的扫描/增量保持 false，
  /// 空 todo 照旧干净 no-op（Plan C T2 语义不变）。
  final bool streamEnrichPending;

  IngestState copyWith({
    IngestPhase? phase,
    int? done,
    int? total,
    ScanResult? lastResult,
    bool clearLastResult = false,
    String? error,
    bool clearError = false,
    int? lastIncrementalCount,
    bool? hasLibrary,
    bool? cancelRequested,
    bool? syncing,
    bool? incrementHint,
    bool? interrupted,
    bool? reconciled,
    bool? enumerating,
    int? streamEnqueued,
    int? streamEnriched,
    bool? streamEnrichPending,
    bool clearStreamProgress = false,
  }) =>
      IngestState(
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
        enumerating: enumerating ?? this.enumerating,
        startedAt: startedAt,
        lastResult: clearLastResult ? null : (lastResult ?? this.lastResult),
        error: clearError ? null : (error ?? this.error),
        lastIncrementalCount: lastIncrementalCount ?? this.lastIncrementalCount,
        hasLibrary: hasLibrary ?? this.hasLibrary,
        cancelRequested: cancelRequested ?? this.cancelRequested,
        syncing: syncing ?? this.syncing,
        incrementHint: incrementHint ?? this.incrementHint,
        interrupted: interrupted ?? this.interrupted,
        reconciled: reconciled ?? this.reconciled,
        streamEnqueued:
            clearStreamProgress ? null : (streamEnqueued ?? this.streamEnqueued),
        streamEnriched:
            clearStreamProgress ? null : (streamEnriched ?? this.streamEnriched),
        streamEnrichPending: streamEnrichPending ?? this.streamEnrichPending,
      );

  /// 滚动速度（张/秒）与剩余秒估算（无数据或非扫描态时 null）。
  (double, int)? get pace {
    // 审计 391/392（2026-11-13）：终态快照保留 startedAt/done/total，无相位
    // 守卫时对已停的扫描算出越来越陈旧的「剩余秒」。非 scanning 一律 null。
    if (phase != IngestPhase.scanning) return null;
    final s = startedAt;
    if (s == null || done < 8) return null; // 前 8 张热身期不稳定
    final el = DateTime.now().difference(s).inMilliseconds / 1000;
    if (el <= 0) return null;
    final speed = done / el;
    final remain = total - done;
    return remain > 0 ? (speed, (remain / speed).ceil()) : (speed, 0);
  }
}

/// 应用数据库单例（WAL album.db；dispose 随 Provider 容器关闭）。
final appDatabaseProvider = FutureProvider<AppDatabase>((ref) async {
  final db = await AppDatabase.open();
  ref.onDispose(db.close);
  return db;
});

/// 缩略图目录（应用支持目录下 thumbs/，长边 512 JPEG）。
final thumbsDirProvider = FutureProvider<Directory>((ref) async {
  final base = await getApplicationSupportDirectory();
  final dir = Directory(p.join(base.path, 'thumbs'));
  if (!dir.existsSync()) dir.createSync(recursive: true);
  return dir;
});

/// MediaScanner 工厂（测试注入点；生产=真实现）。
final mediaScannerFactoryProvider =
    Provider<MediaScanner Function(AppDatabase db, Directory thumbsDir)>(
        (ref) => (db, thumbs) => MediaScanner(
            db: db,
            preprocessor: Preprocessor(
                dao: db.photoMeta,
                thumbsDir: thumbs,
                videoExtractor: VideoKeyframeExtractor(cacheDir: thumbs))));

/// 库版本号：每次入库/增量同步后 bump，驱动 [libraryProvider] 重查。
class LibraryVersion extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final libraryVersionProvider =
    NotifierProvider<LibraryVersion, int>(LibraryVersion.new);

/// 2026-11-21 用户反馈：backlog「继续扫描」CTA 已移除（与启动自动管线
/// runIfNeeded 及顶栏重扫入口重复），原 D-1 pendingTodoProvider 无生产
/// 消费者，随之删除；欠账仍由管线自动消化，不在此重复暴露入口。
///
/// 相册页数据源：库内全部未软删 [PhotoMeta]（按时间升序，P0 口径）。
final libraryProvider = FutureProvider<List<PhotoMeta>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return db.photoMeta.listAll();
});

/// 相册合并设置（2026-09-09 相似组合并展示功能）。
///
/// [enabled] 总开关；[level] 合并灵敏度：
/// - s1：仅删除级（dHash≤4，几乎逐字节相同，合并无争议）
/// - s2：含连拍级（cos≥0.95 / dHash≤8，构图平移/同场景重复）
///
/// SharedPreferences 持久化，UI 切换即时生效（mergedLibraryProvider 重查）。
class AlbumMergeSettings {
  // 2026-09-20 默认改 s2——稳态表只余 s2 行，s1 档零折叠（治本 backlog：落库保留 s1 出身标签）。
  const AlbumMergeSettings({this.enabled = true, this.level = 's2'});

  final bool enabled;
  final String level; // 's1' | 's2'

  AlbumMergeSettings copyWith({bool? enabled, String? level}) =>
      AlbumMergeSettings(
        enabled: enabled ?? this.enabled,
        level: level ?? this.level,
      );
}

class AlbumMergeSettingsController extends StateNotifier<AlbumMergeSettings> {
  AlbumMergeSettingsController() : super(const AlbumMergeSettings());

  static const _kEnabled = 'album_merge_enabled';
  static const _kLevel = 'album_merge_level';

  Future<void> load() async {
    // #54：SP 通道故障保默认档（enabled=true/level=s2），不裸抛。
    try {
      final sp = await SharedPreferences.getInstance();
      state = AlbumMergeSettings(
        enabled: sp.getBool(_kEnabled) ?? true,
        level: sp.getString(_kLevel) ?? 's2', // 2026-09-20 默认改 s2（稳态表只余 s2 行，s1 档零折叠）
      );
    } catch (e) {
      debugPrint('[album-merge] 偏好读取失败: $e');
    }
  }

  Future<void> setEnabled(bool v) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_kEnabled, v);
      state = state.copyWith(enabled: v);
    } catch (e) {
      debugPrint('[album-merge] 偏好写入失败: $e');
    }
  }

  Future<void> setLevel(String v) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_kLevel, v);
      state = state.copyWith(level: v);
    } catch (e) {
      debugPrint('[album-merge] 偏好写入失败: $e');
    }
  }
}

final albumMergeSettingsProvider =
    StateNotifierProvider<AlbumMergeSettingsController, AlbumMergeSettings>(
        (ref) => AlbumMergeSettingsController()..load());

/// 相册页合并数据源：过滤 skipMap.keys，keep 附 groupSize。
/// 设置 enabled=false 时退化为 libraryProvider（全量平铺）。
final mergedLibraryProvider = FutureProvider<List<PhotoMeta>>((ref) async {
  // 2026-09-17 修：必须 watch libraryVersion——旧版漏了，scan 完成后
  // bump 版本只刷新 libraryProvider，相册页（本 provider）不重查，
  // 「扫描完成仍显示库为空」的根因。
  ref.watch(libraryVersionProvider);
  final settings = ref.watch(albumMergeSettingsProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  final all = db.photoMeta.listAll();

  if (!settings.enabled) return all;

  // 按 level 读 skipMap（s1=仅删除级，s2=全表含连拍级）
  final skipMap = settings.level == 's2'
      ? db.dedupMerge.loadSkipMap()
      : db.dedupMerge.loadSkipMapStage1();

  // 构建 keep → groupSize（members.length + 1）
  final groupSizeMap = <String, int>{};
  for (final keep in skipMap.values) {
    groupSizeMap[keep] = (groupSizeMap[keep] ?? 0) + 1;
  }

  // 过滤 skip 图，给 keep 附 groupSize
  return [
    for (final m in all)
      if (!skipMap.containsKey(m.id))
        m.copyWith(groupSize: (groupSizeMap[m.id] ?? 0) + 1),
  ];
});

/// 详情页数据源。
///
/// autoDispose（泄漏镜 L5，2026-11-10）：原为无淘汰 family，用户每分享/
/// 收藏一张就在容器里永久留一个条目（快照 + 状态对象），长用后按「浏览过
/// 的照片数」线性驻留。消费点全是 `read(...future)` + `invalidate`，
/// 无跨页长持，autoDispose 语义不变。
final photoDetailProvider = FutureProvider.autoDispose
    .family<PhotoMeta?, String>((ref, id) async {
  final db = await ref.watch(appDatabaseProvider.future);
  return db.photoMeta.findById(id);
});

/// 详情页 OCR 数据源（P7：OCR 文本暴露）。
final ocrTextProvider =
    FutureProvider.autoDispose.family<OcrRow?, String>((ref, id) async {
  final db = await ref.watch(appDatabaseProvider.future);
  return db.ocrMeta.get(id);
});

/// 摄入控制器：全量扫描（手动按钮触发）+ 增量同步（MediaStore 变更信号）。
class IngestController extends Notifier<IngestState> {
  /// Q0 流式 enrich：扫描会话内队列+常驻批级 worker（只 enrich 已提交页）。
  /// 扫描终态 clear+close 后 worker 排空退出，不跨会话残留。
  StreamEnrichQueue? _streamQueue;
  StreamDedupGate? _streamDedupGate;
  Future<void>? _streamWorker;
  Timer? _debounce;
  Timer? _pillTimer;
  bool _notifyBound = false;
  bool _autoSynced = false;
  bool _syncing = false;
  // 审计 240/241/243（2026-11-13）：显式扫描排队、被挡下的增量信号补跑、
  // 后台熔断说明的生命周期标记（配合 copyWith 的 clearError）。
  bool _scanQueued = false;
  bool _resyncPending = false;
  bool _bgError = false;
  DateTime? _firstChangeAt;

  /// ANR 修复（2026-11-22）：可注入的帧回调调度器，测试可替换为同步执行。
  /// 生产默认走 WidgetsBinding.addPostFrameCallback，测试注入 (_) => cb() 同步执行。
  void Function(void Function() callback) _postFrameScheduler =
      (cb) => WidgetsBinding.instance.addPostFrameCallback((_) => cb());

  /// 测试 seam：注入同步帧调度器（绕过 addPostFrameCallback）。
  @visibleForTesting
  void setPostFrameSchedulerForTesting(void Function(void Function()) scheduler) {
    _postFrameScheduler = scheduler;
  }

  /// T7：扫描进行中标志（SP 持久）。进程在全量扫描中被杀（OOM/滑杀/崩溃）
  /// 时残留 true，下次启动据此恢复「上次扫描被中断」CTA。
  static const _kScanInProgress = 'scan_in_progress';

  /// 断点标志落盘（best-effort）：SP 不可用只丢一次中断提醒，不影响扫描。
  Future<void> _setScanInProgressFlag(bool v) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_kScanInProgress, v);
    } catch (_) {}
  }

  @override
  IngestState build() {
    // ⑪修复：权限 Notifier build() 同步返回 denied、refresh() 异步升 granted；
    // 旧版 ensureAutoSync 在首帧读到 denied 早退后，全 App 无重试路径
    // （indexedStack 切 tab 不重跑 initState，ChangeNotify 又未绑定）。
    ref.listen(permissionControllerProvider, (prev, next) {
      if (next == PermissionState.granted && prev != PermissionState.granted) {
        ensureAutoSync();
      }
    });
    // F4：启动时异步查 DB 照片数，决定首扫 banner 是否展示。
    // null=查询中→banner 收起不闪烁；true=非空库→不显示首扫；false=空库→显示首扫。
    // D-1：两路探针（DB 照片数 + SP 中断标志）都落位才算对账完成；
    // 落位前 UI 保持中性。T7 的中断标志读取在 _reconcileOnStart 内统一驱动。
    unawaited(_reconcileOnStart());
    ref.onDispose(() {
      _debounce?.cancel();
      _pillTimer?.cancel();
      _unbindChangeNotify();
    });
    // 真 controller 首帧尚未查 DB/SP：显式中性，不让 UI 猜状态。
    return const IngestState(reconciled: false);
  }

  /// D-1：启动/回前台的 DB+SP 对账。两路探针都结束后统一置 reconciled，
  /// 保证 UI 不在半查完状态下播报确定结论。
  Future<void> _reconcileOnStart() async {
    await Future.wait([_initHasLibrary(), _initInterruptedFlag()]);
    state = state.copyWith(reconciled: true);
  }

  /// T7：SP 残留 scan_in_progress=true ⇒ 上次进程死在全量扫描中。
  /// 恢复为「可见但不运行」的 idle + interrupted 态（phase 不说谎：此刻确实
  /// 没在扫描，中断事实由 interrupted 标志承载，不新增枚举成员）。
  /// 仅在仍 idle 时落位：若本进程已有扫描启动（极快手点），以活动扫描为准，
  /// 其终态 finally 自会清标志。
  Future<void> _initInterruptedFlag() async {
    try {
      final sp = await SharedPreferences.getInstance();
      if (sp.getBool(_kScanInProgress) ?? false) {
        if (state.phase == IngestPhase.idle) {
          state = state.copyWith(interrupted: true);
          debugPrint('[album-scan] 上次扫描被中断（进程死亡残留标志）');
        }
      }
    } catch (_) {
      // SP 不可用：当无中断处理。
    }
  }

  /// F4：查 DB 照片数，写入 hasLibrary 三态。
  Future<void> _initHasLibrary() async {
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final n = db.photoMeta.count();
      // 审计 393（2026-11-13）：本方法 unawaited，DB 打开期间可能已有新
      // 扫描装上 fresh state——陈旧的空库判定不得烙进扫描/终态快照
      // （copyWith 会把它一路带到 done）。
      if (state.phase == IngestPhase.idle) {
        state = state.copyWith(hasLibrary: n > 0);
      }
    } catch (_) {
      // DB 未就绪/异常：保守走「空库」路径，首扫 banner 仍可见。
      if (state.phase == IngestPhase.idle) {
        state = state.copyWith(hasLibrary: false);
      }
    }
  }

  /// 「扫描入库」：全量扫描（547 张测试集首扫即此路径）。
  ///
  /// [forceAbsent] 仅由用户在熔断错误横幅上二次确认「确实已删除」后传 true：
  /// 缺席量超 15% 时豁免熔断、照常落软删（对抗审查 S7，2026-11-10——真删除
  /// 超阈值时两条对账路径被同一道熔断永久把守，用户本无任何出口）。
  Future<void> startFullScan({bool forceAbsent = false}) async {
    // race-lens F6（2026-11-10）：增量同步不写 phase，只靠 _syncing 自证。
    // 不查它 → 增量枚举途中点全量扫描，两路对同一新资产各跑一次
    // preprocessor（裸 writeAsBytes 缩略图、无原子 rename）→ 撕裂 JPEG。
    if (state.phase == IngestPhase.scanning) return;
    if (_syncing) {
      // 审计 240/241（2026-11-13）：增量占用中不再静默丢弃用户的显式扫描
      // ——排队，占用结束后自动开扫（F6 的防并发语义不变：绝不与增量并行）。
      _scanQueued = true;
      debugPrint('[album-scan] 增量同步占用中，扫描已排队');
      return;
    }
    // race-lens F7（2026-11-10）：扫描页级 upsert 复用的是本页事务开始时的
    // 旧 phash/dhash 快照——与启动迁移（重算 tall 行基准）并发时会把新值
    // 回退成旧基准，而迁移只跑一次（旗标），该行此后永久跨基准漏配。
    // 与 runIfNeeded 同一道门。
    // 全新 state（lastResult 归零）：上一次取消的残留标记不带入新一轮，
    // 管线取消门不会被历史取消预挡（T21）。此 fresh-state 构造即「新扫描
    // 过期点」，勿改回 copyWith（那会保留 lastResult 复活永久早退缺陷）。
    // H2：先置 scanning 再等门——用户点「扫描」立刻看到进度条（含启动准备期），
    // 不再「点了没反应」。等门期间 cancelRequested 仍可置位。
    state = IngestState(
        phase: IngestPhase.scanning,
        startedAt: DateTime.now(),
        enumerating: true);
    // T4：全量扫描开始，启动前台服务保进程。
    unawaited(DataSyncService.start());
    // 审计 396（2026-11-13）：上一轮增量的 pill 收起定时器还挂着——它回调
    // 判 `!= 0` 会把 null 当待收起，往全新扫描快照里写 lastIncrementalCount:0。
    _pillTimer?.cancel();
    final gate = PipelineController.startupGate;
    if (gate != null) {
      try {
        await gate;
      } catch (e) {
        debugPrint('[album-scan] 启动门闸失败，继续扫描: $e');
      }
    }
    // H2：等门期间用户可能点了取消——复查 cancelRequested，已请求则不开扫、
    // 落取消终态（与正常取消路径同语义：done + cancelled，cancelRequested 重置）。
    if (state.cancelRequested) {
      // H2×H3（2026-11-11）：准备期取消不是「库已对完账」，而是主动放弃了
      // 一次未开跑的全量扫描。上一轮若残留 interrupted（进程曾死于扫描中），
      // 库仍残缺：fresh state 已把它清零，这里必须重新置位并保留持久标志，
      // 否则回前台清掉 cancelled 后，H3 门两判据皆假 → 残缺库自动 enrich，
      // 「继续扫描」CTA 也一并消失。持久标志由下次启动 _initInterruptedFlag
      // 读取，本进程的 interrupted 由此处同步落位，两条通道恒一致。
      state = state.copyWith(
        phase: IngestPhase.done,
        lastResult: const ScanResult(
            processed: 0,
            skipped: 0,
            removed: 0,
            cancelled: true,
            cancelCause: ScanCancelCause.cancelledBeforeStart),
        cancelRequested: false,
        interrupted: true,
        enumerating: false,
      );
      // 内存 interrupted 与持久标志同步置位：下次冷启动仍能恢复中断态。
      await _setScanInProgressFlag(true);
      debugPrint('[album-scan] 准备期已取消，不开扫（保留中断态）');
      return;
    }
    debugPrint('[album-scan] start');
    final t0 = DateTime.now();
    try {
      // T7：扫描真正开跑前落「进行中」标志；终态（成功/取消/错误）在
      // finally 统一清除——任何异常路径都不许残留 true，否则下次启动
      // 出现假「中断」横幅（比原缺陷更糟）。
      await _setScanInProgressFlag(true);
      final scanner = await _scanner();
      final db = await ref.read(appDatabaseProvider.future);
      // Q0：每次扫描新建会话队列，页提交只入队已落库 id；批级 worker
      // 独立排空，与全局 12 段管线不共享单飞门/状态。
      final queue = StreamEnrichQueue();
      _streamQueue = queue;
      // A4：扫描会话级增量近重复门——页提交先判 pHash 近重复，重复成员
      // 延期到收尾按 keeper 结算；零跨会话状态，失败成员回队自愈。
      final dedupGate = StreamDedupGate();
      _streamDedupGate = dedupGate;
      // 测试替身用 noSuchMethod 兜底方法但不实现具体字段 setter；守卫让
      // 这类旧夹具照旧跑扫描（它们本就不回调页 id）。生产真身恒可挂。
      try {
        scanner.onCommittedIds = (ids) {
          // A4：同页顺序提交——先入队 keeper（其 pHash 登记为已见），
          // 后到的近重复成员延期，避免同一突发组全部上传。
          final immediate = <String>[];
          for (final id in ids) {
            final meta = db.photoMeta.findById(id);
            final verdict = dedupGate.judge(id, meta?.phash);
            if (!verdict.nearDup) immediate.add(id);
          }
          final added = queue.enqueue(immediate);
          if (added.isEmpty) return;
          _streamWorker ??= ref
              .read(enrichControllerProvider.notifier)
              .runStreamBatch(
            queue,
            // Q=worker 真正接手处理的 id（已 done 页/dedup skip 成员扣除），
            // 不是「所有入队 id」。成熟库重扫队列排空时才不会停在假 0/N。
            onAccountable: (accountable) {
              state = state.copyWith(
                  streamEnqueued: (state.streamEnqueued ?? 0) + accountable);
            },
            onProgress: (done) {
              // Q0 B2r3：worker 真成功处理过至少一张 → 记下"本扫描用了流 enrich"。
              // 扫后整轮的 todo=0 时，管线据此放行一次全表 dedup1（跨页
              // 重复对批 worker 按页粗筛抓不到），消费后由管线清零。
              state = state.copyWith(
                  streamEnriched: done,
                  streamEnrichPending: done > 0 ? true : null);
            },
          );
          debugPrint('[album-scan] 批级 enrich 入队 ${added.length} 张'
              '（队列 ${queue.length}）');
        };
      } on NoSuchMethodError {
        debugPrint('[album-scan] 页 id 流不可用（测试替身），本轮无批级 enrich');
      }
      final result = await scanner.fullScan(
        onProgress: (done, total) {
          // 首个进度回调=枚举已完成且 total 可信：退出枚举文案，切 N/M。
          state = state.copyWith(done: done, total: total, enumerating: false);
          // S2.0：logcat 进度（WAL 大小球观测的替代），tag=album-scan。
          if (done % 50 == 0 || done == total) {
            debugPrint('[album-scan] progress $done/$total');
          }
        },
        onPageCommit: (committed) {
          // 渐进可见：每页落库即 bump（照片逐页出现，不等全程扫完）。
          ref.read(libraryVersionProvider.notifier).bump();
          debugPrint('[album-scan] committed $committed');
        },
        // 取消钩子：批/页边界轮询 cancelRequested（安全点停止，不硬断）。
        isCancelled: () => state.cancelRequested,
        forceAbsent: forceAbsent,
      );
      ref.read(libraryVersionProvider.notifier).bump();
      final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
      debugPrint('[album-scan] 耗时 ${secs.toStringAsFixed(1)}s');
      // Q0 fix round 1：必须先关队列+等批 worker 排空，再发布扫描终态。
      // album_page 的 done 监听会同步触发整轮管线（enrichController.start()）；
      // 若终态先落，整轮与批 worker 会各自拿 DB todo 快照，同一 id 双上传。
      // 扫描相位保持 scanning 到 worker 退出，顺带让 rapid re-scan 走既有
      // scanning 守卫——不会出现新队列无人消费的静默丢批。
      //
      // 门本身仍只拦整轮管线（retryNeedsQueue）；这里等的是批 worker，
      // pipeline 的启动迁移门与本批 enrich 互不依赖，不构成死锁。
      await _closeStreamEnrichSession();
      // 取消=正常终态 done（非错误）。cancelRequested 随终态快照清除。
      // 熔断=数据保住了但扫描未完成：必须落用户可见错误，不能报「完成」。
      // 枚举可信度门（B#1）：欠枚举/重复 ID/与 DB 真相零交集都是残缺枚举。
      // 这里绝不制造 fused=true——那是「确认已删除」破坏性出口的开关，
      // 残缺枚举下按它只会把未扫到的活照片落墓碑。
      if (result.partialEnumeration) {
        state = state.copyWith(
          phase: IngestPhase.error,
          error: '扫描不完整，请检查相册权限后重试',
          lastResult: result,
          cancelRequested: false,
        );
      } else if (result.fused) {
        // 对抗审查 S7（2026-11-10）：原文案只归因权限，而「用户自己在系统
        // 相册删了大量照片」是完全合法且重试不可修复的状态——那样只会把用户
        // 推进「重试→再熔断」的永久循环。
        //
        // 对抗复审 F1（2026-11-10）：三因全文 114 字，状态条在真实手机宽度
        // （360~412dp）需要 10~15 行才排得下，任何 maxLines 帽都会把它裁掉。
        // 因此 error 文案只留一句可在单行内读完的结论（含缺席计数），三因
        // 分流与唯一出口的完整指引由状态条的错误对话框呈现（用户在那里决策）。
        final n = result.fusedMissingCount;
        state = state.copyWith(
          phase: IngestPhase.error,
          error: n > 0
              ? '检测到 $n 张照片在本机相册中已不存在，已暂停对账'
              : '检测到大量照片缺失，已暂停对账',
          lastResult: result,
          cancelRequested: false,
        );
      } else {
        state = state.copyWith(
            phase: IngestPhase.done, lastResult: result, cancelRequested: false);
      }
      if (result.cancelled) {
        debugPrint(
          '[album-scan] cancelled at ${result.processed}/${state.total}',
        );
      }
      debugPrint(
        '[album-scan] done processed=${result.processed} '
        'unchanged=${result.unchanged} skipped=${result.skipped} '
        'removed=${result.removed}',
      );
      _bindChangeNotify();
    } catch (e) {
      state = state.copyWith(
          phase: IngestPhase.error,
          // 审计 92（2026-11-13）：公开错误字段不再放原始异常文本（360dp 单行
          // 放不下、英文/路径用户读不懂）；原始细节只落下方 debugPrint。
          error: '内部错误，请重试',
          cancelRequested: false,
          // 抛异常时上一轮的 lastResult 已不代表本轮结果；留着会让状态条
          // 把「确认已删除」钮（S7 熔断出口）错配到无关异常文案旁。
          clearLastResult: true);
      debugPrint('[album-scan] error $e');
    } finally {
      // 异常路径兜底收口（正常路径已在终态前排空，此处幂等 no-op）。
      await _closeStreamEnrichSession();
      // T4：全量扫描结束（成功/取消/错误），停止前台服务。
      unawaited(DataSyncService.stop());
      // T7：终态统一清标志（取消走上方正常终态分支，同样到达这里）。
      await _setScanInProgressFlag(false);
      // 审计 241（2026-11-13）：扫描期间被挡下的增量信号（防抖到点时正在
      // 扫描）不在终态后丢失——补跑一次。
      if (_resyncPending) {
        _resyncPending = false;
        try {
          unawaited(_syncIncremental());
        } catch (_) {}
      }
      // T5 fix round 1：scan 的 error/取消终态不产生 done 事件，album_page
      // 的 done 监听够不到——排队重试只能从这条唯一终态出口兜底消费。
      // 成功 done 时监听已先行清旗标，本调用严格 no-op（无双跑）。
      try {
        await ref
            .read(pipelineControllerProvider.notifier)
            .consumeQueuedRetryOnScanTerminal();
      } catch (e) {
        // 兜底消费失败绝不能盖过/顶替本轮扫描的真实终态（成功/error/取消）。
        debugPrint('[album-scan] 排队管线重试消费失败: $e');
      }
    }
  }

  /// Q0 流式会话收口：关队列唤醒 worker 排空后清残。幂等，正常/异常终态
  /// 都可调；已 enrich 的照片保留（真进度），未消费 id 不留残留/不留 worker。
  Future<void> _closeStreamEnrichSession() async {
    final q = _streamQueue;
    final gate = _streamDedupGate;
    _streamQueue = null;
    q?.close();
    final w = _streamWorker;
    _streamWorker = null;
    if (w != null) {
      try {
        await w;
      } catch (e) {
        debugPrint('[album-scan] 批级 enrich 收尾失败: $e');
      }
    }
    // A4：worker 排空后才知道 keeper 是否真完成。能解析的成员走既有拷贝
    // 路径拿 keeper 结果；keeper 未完成/无 skip 映射的成员回队，由扫后
    // 全轮 DB todo 自愈（或下一轮管线 dedup1 重算），绝不静默吞片。
    if (q != null && gate != null && gate.deferredIds.isNotEmpty) {
      final db = await ref.read(appDatabaseProvider.future);
      final doneIds = await ref
          .read(enrichControllerProvider.notifier)
          .confirmedDoneIdsForGate();
      final skipMap = db.dedupMerge.loadSkipMap();
      final verdict = gate.resolve(doneIds, skipMap);
      if (verdict.copyMemberIds.isNotEmpty) {
        final members = [
          for (final id in verdict.copyMemberIds) db.photoMeta.findById(id),
        ].whereType<PhotoMeta>().toList();
        applyDedupMemberCopies(db, members, skipMap);
      }
      if (verdict.requeueIds.isNotEmpty) q.enqueue(verdict.requeueIds);
      gate.clear();
    }
    // 终态后双轨收起：必须在 worker 排空之后（否则 worker 处理关闭前
    // 接手的最后一批时仍会回调，把非 null 的 streamEnriched 漏进终态）。
    state = state.copyWith(clearStreamProgress: true);
    q?.clear();
  }

  /// 管线在扫后整轮已跑过全表 dedup1 后调用：消费流会话旗标。
  /// 幂等——重复调用不再改变任何状态；下一次无流工作的空 todo 轮回干净
  /// no-op（Plan C T2 语义）。
  void consumeStreamEnrichPending() {
    if (!state.streamEnrichPending) return;
    state = state.copyWith(streamEnrichPending: false);
  }

  /// 请求取消当前全量扫描（SC1）：仅在 scanning 时置位（幂等）。
  /// 不动 IngestPhase 枚举——`cancelRequested && phase==scanning` 即
  /// 「正在取消」展示态；实际停止发生在 scanner 的批/页安全点。
  void requestCancel() {
    if (state.phase != IngestPhase.scanning) return;
    if (state.cancelRequested) return; // 幂等
    state = state.copyWith(cancelRequested: true);
    debugPrint('[album-scan] cancel requested');
  }

  /// 2026-11-21：顶栏刷新=立即增量（免 5s 防抖）。忙碌时 no-op —— 扫描、
  /// 增量、管线、对账都在飞时再来一轮只会双写同一资产。
  void runIncrementalNow() {
    if (state.phase == IngestPhase.scanning ||
        state.syncing ||
        !state.reconciled ||
        ref.read(pipelineControllerProvider).phase == PipelinePhase.running) {
      return;
    }
    _debounce?.cancel();
    _firstChangeAt = null;
    unawaited(_syncIncremental());
  }

  /// 相册页进入时调用（已授权且库非空）：注册变更监听 + 补一次增量。
  /// 库为空时不动作，等用户点首扫 CTA。
  void ensureAutoSync() {
    debugPrint('[ingest] ensureAutoSync autoSynced=$_autoSynced '
        'phase=${state.phase} perm=${ref.read(permissionControllerProvider)}');
    if (_autoSynced || state.phase == IngestPhase.scanning) return;
    if (ref.read(permissionControllerProvider) != PermissionState.granted) {
      debugPrint('[ingest] ensureAutoSync 早退：权限未就绪（⑪竞态观测点）');
      return;
    }
    _autoSynced = true;
    _bindChangeNotify();
    unawaited(_syncIncremental());
  }

  /// App 从后台恢复：补一次增量（后台期间新拍的照片）。
  ///
  /// 权限不复用 provider 缓存——用户可能刚在系统设置收回授权，缓存是陈旧
  /// 值；陈旧 granted 会把空/残缺的 MediaStore 枚举喂进增量墓碑逻辑。这里
  /// 实时查双通道状态，未授权直接早退且不碰 DB。
  Future<void> onAppResumed() async {
    // D-1：回前台先回到未对账中性态，DB/SP 重查后再放行确定结论。
    if (state.phase != IngestPhase.scanning) {
      state = state.copyWith(reconciled: false);
      unawaited(_reconcileOnStart());
    }
    if (state.phase == IngestPhase.scanning) return;
    // T21：取消标记的过期点。lastResult.cancelled 是纯内存态且 copyWith
    // 原本清不掉，一次取消曾让本进程此后每次 runIfNeeded 都早退——已提交
    // 照片永远等不到向量。回前台即「取消已过期」：清残留放行自动 enrich；
    // 取消当轮的即时保护不变（扫描终态触发的首轮 runIfNeeded 仍被门挡住）。
    // 置于权限查询之前：本方法的同步前缀先于 album_page 随后的 runIfNeeded
    // 执行，清除对当轮管线门即时生效（见 album_page didChangeAppLifecycleState）。
    if (state.lastResult?.cancelled == true) {
      state = state.copyWith(clearLastResult: true);
      debugPrint('[ingest] 回前台清除历史取消标记');
    }
    try {
      final resolved = resolvePhotoPermissionStatus(
          await Permission.photos.status, await Permission.storage.status);
      if (resolved != PermissionState.granted) {
        debugPrint('[ingest] onAppResumed 早退：实时权限=$resolved（未授权不跑增量）');
        return;
      }
    } catch (e) {
      // 查询失败（测试环境无平台通道/ROM 异常）：保守早退，宁可少跑一轮。
      debugPrint('[ingest] onAppResumed 权限查询失败，保守早退：$e');
      return;
    }
    _bindChangeNotify();
    // ANR 修复（2026-11-22）：延后增量同步到首帧后，避免回前台时立即触发
    // 26 页枚举（每页平台通道调用）阻塞主 isolate 导致输入事件排队。
    // addPostFrameCallback 让 UI 先渲染一帧，用户可立即交互（返回键 <500ms）。
    _postFrameScheduler(() {
      unawaited(_syncIncremental());
    });
  }

  /// MediaStore 变更信号（LineageOS AOSP 实现可信）。
  ///
  /// 事件负载格式随 ROM 版本变化，只当「库变了」信号用；5s 防抖后走
  /// 计数差异定位实际新增项（鲁棒于负载格式，且天然覆盖信号丢失场景）。
  void _onStoreChanged(MethodCall call) {
    // 2026-11-21：信号到达即点亮「有新照片可收」；防抖增量跑完再清。
    // 忙碌态顶栏隐藏该点（进度自身已是反馈），信号照常进防抖链。
    state = state.copyWith(incrementHint: true);
    // 审计 395/241（2026-11-13）：持续变更流会不断重置 5s 防抖、把增量饿死
    // 到事件停止之后——总等待设上限（15s），到点立即跑，不再重新武装定时器。
    _firstChangeAt ??= DateTime.now();
    _debounce?.cancel();
    if (DateTime.now().difference(_firstChangeAt!) >=
        const Duration(seconds: 15)) {
      _firstChangeAt = null;
      unawaited(_syncIncremental());
    } else {
      _debounce = Timer(const Duration(seconds: 5), _syncIncremental);
    }
  }

  Future<void> _syncIncremental() async {
    if (_syncing || state.phase == IngestPhase.scanning) {
      // 审计 241（2026-11-13）：被挡下的同步请求不丢——置挂起标记，由
      // 占用者（本方法轮次末尾/全量扫描终态 finally）补跑一次。
      _resyncPending = true;
      return;
    }
    // 2026-11-21：本轮明知道要枚举，先撤掉「有新照片」提示点，
    // 忙碌态顶栏本就不展示；枚举完若未发现新内容则不会再亮。
    if (state.incrementHint) {
      state = state.copyWith(incrementHint: false);
    }
    // T1 复审 M1（2026-11-15）：guard 通过后背靠背置位，两者之间不得插入
    // 任何 await——否则 DB 读取窗内第二个调用者同样过 guard，双跑增量（双
    // preprocessor 处理同一新资产，撕裂 JPEG 灾害类，见 F6）。
    _syncing = true;
    state = state.copyWith(syncing: true);
    // T4：增量同步开始，启动前台服务保进程。
    unawaited(DataSyncService.start());
    // scanbar-ux T1a（M3 判据真源）：空库改道判定放头部。判据用
    // photoMeta.count(includeDeleted: true) 实查（首装判据=DB 从未有过任何
    // 照片记录，含墓碑/回收站），不用 hasLibrary 三态（null 竞态，M2 骨架闪
    // 同源）。首装首摄 → 改道全量扫描：phase 写点+每页 bump+done 事件三合一
    // （钉顶进度条+照片逐页上 feed）。只余墓碑/回收站的存量库不算空——
    // 增量路的复活链（Task 7）是它们唯一的回家通道，改道会丢。DB 读取失败
    // 按既有增量路径兜底（异常由下方大 catch 落账）。
    int dbRows = -1;
    try {
      dbRows = (await ref.read(appDatabaseProvider.future))
          .photoMeta
          .count(includeDeleted: true);
    } catch (e) {
      debugPrint('[ingest] 空库判定 DB 读取失败，按增量路径继续: $e');
    }
    if (dbRows == 0) {
      debugPrint('[ingest] 库为空，自动同步改道全量扫描');
      // 改道 return 不经下方 try/finally：先手动复位占用旗标再改道，
      // startFullScan 的 _syncing 守卫才能直接放行而非排队绕一圈（判定窗
      // 内被挡的信号已挂 _resyncPending，由全量扫描终态 finally 补跑）。
      _syncing = false;
      state = state.copyWith(syncing: false);
      unawaited(startFullScan());
      return;
    }
    try {
      _firstChangeAt = null; // 本轮消费掉防抖累计窗口，下一轮重新起算
      final scanner = await _scanner();
      final db = await ref.read(appDatabaseProvider.future);
      final (added, missing, storeIds) = await scanner.diffAgainstStoreWithIds();
      // 枚举残缺时绝不做墓碑/复活这两类破坏性对账：新增入库照常（幂等），
      // 缺席推断与复活推断都要求一份完整的 store 集合。
      // 缺失可信度契约不等于可信；只能继续幂等新增，禁止墓碑与复活。
      bool trusted = false;
      try {
        trusted = scanner.enumerationTrustworthy(storeIds);
      } on NoSuchMethodError {
        trusted = false;
      }
      if (!trusted) {
        debugPrint('[ingest] 增量枚举不可信，跳过墓碑/复活对账');
      }
      debugPrint('[ingest] incremental diff added=${added.length} missing=${missing.length}');

      // #34：本轮各对账分支的实际 DB 写计数，try 末尾统一推一次库版本。
      int revived = 0;
      int tombstoned = 0;
      int okIngested = 0;
      // 审计 243（2026-11-13）：本轮是否刚写过后台熔断说明（刚写的不能在
      // 轮末立刻被「清残留」逻辑清掉）。
      bool fusedThisRound = false;

      // Task 7 + B#4：只复活「系统相册文件消失」产生的墓碑。用户永久
      // 隐藏、回收站到期、来源不明的存量墓碑不在候选集内——它们的媒体
      // 文件仍在 MediaStore，若按全部 deleted=2 求交会把用户明确隐藏的
      // 照片悄悄放回相册。
      final tombstonedIds = db.photoMeta.externallyMissingTombstonedIds();
      final toRevive =
          trusted ? storeIds.intersection(tombstonedIds) : <String>{};
      if (toRevive.isNotEmpty) {
        // 安全保险：若复活量超墓碑总量 50% → 跳过并警告（防 MediaStore 枚举部分失败导致误复活）
        // 单个墓碑不触发熔断（允许 100% 复活），多墓碑时才检查阈值
        if (tombstonedIds.length > 1 && toRevive.length > tombstonedIds.length * 0.5) {
          debugPrint('[ingest] 墓碑复活跳过：${toRevive.length}/${tombstonedIds.length} 超 50% 阈值，疑似枚举异常');
        } else {
          revived = scanner.reviveMissing(toRevive);
          debugPrint('[ingest] 墓碑复活 $revived 张');
        }
      }

      // D1：外部减量落墓碑（用户在系统相册删图后，增量同步检测到的 missing 集
      // 直接落 deleted=2 墓碑，不进回收站——文件已不存在，恢复会悬空）。
      // 15% 熔断：missing 超过活照片 15% 视为枚举故障（如 MediaStore 短暂不可用），
      // 跳过墓碑避免误杀。
      if (trusted && missing.isNotEmpty) {
        final live = db.photoMeta.count(); // deleted=0
        if (shouldFuseMassRemoval(
            liveCount: live, removedCount: missing.length)) {
          // 增量是后台旁路：只留 debugPrint 与 error 说明，不把状态条染红。
          // 审计 390/F4a（2026-11-13）：全量熔断终态在屏时，「确认已删除」
          // 破坏性出口与其错误文案成对——后台说明不得覆写该文案，只落日志。
          if (state.lastResult?.fused == true) {
            debugPrint('[ingest] FUSE: 全量熔断终态在屏，后台说明只落日志');
          } else {
            state = state.copyWith(
                error: '增量收录跳过删除检测：检测到大量照片缺失，可能是权限或系统相册服务异常。');
            _bgError = true;
            fusedThisRound = true;
          }
          debugPrint('[ingest] FUSE: missing=${missing.length} > 15% of live=$live, skip（疑似枚举故障）');
        } else {
          tombstoned = scanner.tombstoneMissing(missing);
          debugPrint('[ingest] 外部减量 $tombstoned 张落墓碑');
        }
      }
      var incrementalTotal = 0;
      if (added.isNotEmpty) {
        // 2026-11-21：增量有真实新增才驱动既有 done/total 进度文案——
        // 「正在入库 X/Y」按 `syncAssetsByIds` 每批实际落库数前进；
        // 无新增的纯墓碑/复活轮仍只显「扫描中（增量）」短态。
        incrementalTotal = added.length;
        state = state.copyWith(
            phase: IngestPhase.scanning,
            done: 0,
            total: incrementalTotal,
            enumerating: false);
        // 审计 245（2026-11-13）：pill 取 scanner 实际入库数——逐资产解码/
        // 处理失败被 scanner 吞掉时不再虚报请求量；失败资产仍在 store 而不在
        // 库内，下轮 diff 会再次报为 added，天然重试。
        okIngested = await scanner.syncAssetsByIds(added, onCommit: (committed) {
          // 2026-11-21：真正的增量入库进度（成功落库数 / 请求新增数）。
          state = state.copyWith(done: committed, total: incrementalTotal);
          // scanbar-ux T1b：渐进可见对齐全扫 onPageCommit 惯例——按批 bump
          // libraryVersion（50 张/批），照片逐步上 feed 不等轮末；异常中断时
          // 已发生的批 bump 保留（无回滚），已入库部分照常可见。不足一批的
          // 尾批由轮末既有条件 bump（#34）兜底。
          if (committed % 50 == 0) {
            ref.read(libraryVersionProvider.notifier).bump();
          }
        });
        if (okIngested > 0) {
          _pillTimer?.cancel();
          _pillTimer = Timer(const Duration(seconds: 6), () {
            // 审计 396（2026-11-13）：null（从未收录）不算「待收起」。
            if (state.lastIncrementalCount != null &&
                state.lastIncrementalCount != 0) {
              state = state.copyWith(lastIncrementalCount: 0); // 展示窗到期收起
            }
          });
          // 审计 236/328（2026-11-13）：增量收录成功即刷新首扫 banner 三态
          // （hasLibrary 曾冻结在启动时的空库判定）；中断态清理由下方
          // 「可信 diff 统一收口」负责——added 部分成功不能冒充全库对账完成。
          state = state.copyWith(
              lastIncrementalCount: okIngested,
              hasLibrary: true);
          debugPrint(
              '[ingest] incremental +$okIngested（请求 ${added.length}）');
        } else {
          debugPrint('[ingest] incremental 请求 ${added.length} 张，实际入库 0');
        }
      }
      if (added.isNotEmpty && state.phase == IngestPhase.scanning) {
        state = state.copyWith(
            phase: IngestPhase.idle,
            total: incrementalTotal);
      }
      // #34：libraryProvider/mergedLibraryProvider 只靠手动 bump 重建（无
      // DB 流监听），纯减量轮次（只落墓碑/复活、无新增）此前漏推版本，
      // 相册网格会继续渲染已消失的照片。本轮有任何 DB 写即推一次。
      if (revived > 0 || tombstoned > 0 || okIngested > 0) {
        ref.read(libraryVersionProvider.notifier).bump();
      }
      // T2（2026-11-21）：被杀扫描残页会在 diff 里以 added 出现；全成功回补
      // 与零 added 的可信对账都已收口。必须在 runAfterIngest 之前清门，
      // 否则同轮管线仍被 H3 挡住。不可信枚举、部分入库、fused，以及准备期
      // 主动取消（B 类）都不算对账完成，保留中断态与 CTA。
      final canCloseInterrupted = trusted &&
          !fusedThisRound &&
          state.lastResult?.fused != true &&
          state.lastResult?.cancelCause !=
              ScanCancelCause.cancelledBeforeStart &&
          (added.isEmpty || okIngested == added.length);
      if (canCloseInterrupted && state.interrupted) {
        final wasCancelledMidScan =
            state.lastResult?.cancelled == true &&
                state.lastResult?.cancelCause == ScanCancelCause.interrupted;
        state = state.copyWith(
          interrupted: false,
          clearLastResult: wasCancelledMidScan,
        );
        await _setScanInProgressFlag(false);
        debugPrint('[ingest] 可信增量对账收口，清除中断态');
      }
      // 审计 236 同面（2026-11-13）：复活轮次同样让库变非空，首扫 banner
      // 三态一并刷新。
      if (revived > 0 && state.hasLibrary == false) {
        state = state.copyWith(hasLibrary: true);
      }
      // 审计 243/397（2026-11-13）：后台熔断说明是短命提示——下一轮正常
      // 对账收尾即清（copyWith 原本清不掉 error，曾永久残留「大量照片缺失」）。
      // 全量熔断文案（_bgError=false）不受影响。
      if (_bgError && !fusedThisRound) {
        _bgError = false;
        state = state.copyWith(clearError: true);
      }
    } catch (e) {
      // 增量失败下次信号/打开页面重试，全量扫描兜底——仅去掉静默。
      // 异常也要撤下临时扫描相位（if added>0 才写），避免卡在 scanning。
      if (state.phase == IngestPhase.scanning) {
        state = state.copyWith(phase: IngestPhase.idle);
      }
      // 审计 329（2026-11-13）：一次性自动同步失败不再永久吞掉后续
      // ensureAutoSync 的重试资格（_autoSynced 原本只置不清）。
      _autoSynced = false;
      debugPrint('[ingest] incremental error $e');
    } finally {
      _syncing = false;
      state = state.copyWith(syncing: false);
      // T4：增量同步结束，停止前台服务。
      unawaited(DataSyncService.stop());
    }
    // 审计 240/241（2026-11-13）：占用结束——排队的显式扫描自动开扫，
    // 同步期间新到/被挡下的增量信号补跑一次。挂起标记若在补跑轮内又置上
    // （扫描启动、新占用），由对应终态/轮末继续消费，事件驱动下必然收敛。
    try {
      if (state.phase != IngestPhase.scanning) {
        if (_scanQueued) {
          _scanQueued = false;
          unawaited(startFullScan());
        } else if (_resyncPending) {
          _resyncPending = false;
          unawaited(_syncIncremental());
        } else {
          // scanbar-ux T2 饿死补救（B1 处方）：增量同步正常收尾且无排队
          // 工作时补一次管线触发——此前管线只靠外部触发（进页/回前台/
          // done 监听），摄入门挡掉的自动轮会悬空等到下次外部触发才接续，
          // MediaStore 事件缺口同此治愈。执行点在 syncing 复位（上方
          // finally）之后，不会被管线侧中央摄入门挡回；runIfNeeded 自带
          // 幂等/busy 门，重入无害。T5：排队的手动重试也在此消费（恰好一次）。
          unawaited(
              ref.read(pipelineControllerProvider.notifier).runAfterIngest());
        }
      }
    } catch (_) {
      // 容器已释放等边缘：工作项随生命周期丢弃。
    }
  }

  Future<MediaScanner> _scanner() async {
    final db = await ref.read(appDatabaseProvider.future);
    final thumbs = await ref.read(thumbsDirProvider.future);
    return ref.read(mediaScannerFactoryProvider)(db, thumbs);
  }

  void _bindChangeNotify() {
    if (_notifyBound) return;
    try {
      PhotoManager.addChangeCallback(_onStoreChanged);
      // startChangeNotify 内部调用平台通道，返回的 Future 可能异步抛出错误
      // （测试环境无平台通道），用 unawaited + catchError 捕获
      unawaited(PhotoManager.startChangeNotify().catchError((_) {}));
      _notifyBound = true;
      debugPrint('[ingest] changeNotify bound');
    } catch (e) {
      // 测试环境无平台通道 / ROM 不支持：静默，手动重扫兜底。
      debugPrint('[ingest] changeNotify bind fail: $e');
    }
  }

  void _unbindChangeNotify() {
    if (!_notifyBound) return;
    try {
      PhotoManager.removeChangeCallback(_onStoreChanged);
      // stopChangeNotify 返回 Future（异步平台通道），测试环境可能异步抛出错误
      unawaited(PhotoManager.stopChangeNotify().catchError((_) {}));
    } catch (_) {}
    _notifyBound = false;
  }
}

final ingestControllerProvider =
    NotifierProvider<IngestController, IngestState>(IngestController.new);
