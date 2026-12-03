/// 事件 VLM 重命名编排（V7，2026-09-13）：设置页「开始」→ 全量事件
/// 分批并发（AppConfig.eventVlmConcurrency，当前 32）看图命名 → event_dao.updateName 落库。
///
/// 代表选择（D 课堂教训）：tag 多数派成员优先（danbooru 错标时 VLM
/// 以图为准仍能纠偏），多数派内取首/中/尾去重 ≤3 张。
///
/// 2026-09-17 两阶段（L4 复活）：
/// - 阶段 A：簇 VLM 命名（未名簇≥2 张）→ cluster_dao.setName
/// - 阶段 B：事件 rebuild（吃新簇名，兜底链升级）
/// - 阶段 C：事件 VLM 命名（现有逻辑）
/// - 阶段 D：evtidx 重建
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../core/db/event_dao.dart' show EventRow;
import '../../domain/photo_meta.dart' show PhotoMeta;
import '../../domain/tag_taxonomy.dart' show kMainTagNames;
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/llm/event_vlm_namer.dart';
import '../events/event_controller.dart';
import '../events/event_index_service.dart';
import '../events/segment_profile.dart';
import '../local_mode/active_mode.dart';
import '../pipeline/pipeline_controller.dart'
    show PipelinePhase, PipelineState, pipelineControllerProvider;
import '../scan/ingest_controller.dart' show appDatabaseProvider, libraryVersionProvider;

/// 重命名阶段。
enum EventVlmPhase { idle, running, done, error }

class EventVlmState {
  const EventVlmState({
    this.phase = EventVlmPhase.idle,
    this.stage = '',
    this.done = 0,
    this.total = 0,
    this.failed = 0,
    this.skipped = 0,
    this.localSkipped = false,
  });

  final EventVlmPhase phase;
  final String stage; // ''|clusters|events|evtidx（2026-09-18 进度展示）
  final int done;
  final int total;
  final int failed;

  /// 多主题段跳过数（v3 适配 2026-09-25）：跳过≠失败，不进批次不耗 API。
  final int skipped;

  /// 本地档拒跑云端命名的诚实态（2026-11-13）：非失败，仅披露原因；
  /// 失败语义（phase=error/failed>0）只留给真实失败。
  final bool localSkipped;
}

/// 设置页副标题文案（顶层函数供测试）。「命名完成还在转」修复：
/// evtidx 阶段（67 条事件串行重嵌 1-3 分钟）必须可见。
String eventVlmSubtitle(EventVlmState s) {
  if (s.phase != EventVlmPhase.running) {
    if (s.localSkipped) {
      return '本地模式不进行云端命名（缩略图与 OCR 不出端）';
    }
    if (s.phase == EventVlmPhase.error) {
      return '两阶段命名未全部完成：失败 ${s.failed} 项，可稍后重试';
    }
    if (s.phase == EventVlmPhase.done && s.failed > 0) {
      return '两阶段命名已完成，但有 ${s.failed} 项失败，可重试补名';
    }
    return '看图命名未名簇与全部事件（两阶段）· 全量一次约 0.1-0.5 元';
  }
  // #314（2026-11-13）：done 是「已处理」口径（含失败项），失败数必须
  // 在进度行可见，不让「10 项全失败」伪装成 10/10 全成。
  final extra = [
    if (s.failed > 0) '失败 ${s.failed}',
    if (s.skipped > 0) '跳过 ${s.skipped} 多主题段',
  ].join('，');
  final suffix = extra.isEmpty ? '' : '（$extra）';
  return switch (s.stage) {
    'clusters' => s.total > 0
        ? '簇命名中 ${s.done}/${s.total}$suffix'
        : '簇命名中 ${s.done}$suffix',
    'evtidx' => '事件索引重建中…（改名已完成）',
    _ => '事件命名中 ${s.done}/${s.total}$suffix',
  };
}

final eventVlmControllerProvider =
    StateNotifierProvider<EventVlmController, EventVlmState>((ref) {
  return EventVlmController(ref);
});

class EventVlmController extends StateNotifier<EventVlmState> {
  EventVlmController(this._ref) : super(const EventVlmState());

  final Ref _ref;

  /// 全局单飞：设置页全量重命名与管线阶段 A 共用一把锁，跨调用方一律
  /// 互斥，防止 state 被先完成的调用写回 done 造成双开、重复计费与交替写库。
  /// ponytail: 同一进程内两入口共用一把锁；跨进程并发由数据库路径约束，暂不需要。
  /// 反向窗口（本波接受）：renameAll 开跑后管线才启动，则管线 L1-L3 命名段
  /// 仍可能与阶段 A/C 交替写簇名；收口需要管线侧共享同锁或本控制器暴露
  /// 运行中态，本文件不另造一套跨控制器状态。
  bool _inFlight = false;

  /// 本地档跳过整条云端命名链：缩略图、OCR 摘录、标签与日期都不出端。
  static Future<bool> cloudNamingAllowed() async =>
      await ActiveModePrefs.current() == ActiveMode.cloud;

  /// 管线仍在跑时拒绝手动全量重命名：整轮都会读写 event/photo_event
  /// 与簇名，和 renameAll 是同一批表。仅检查本控制器的锁不够，管线
  /// 调用阶段 A 返回后仍会继续跑事件重建与索引；早期阶段也会进入尾段。
  static bool pipelineBusy(PipelineState s) =>
      s.phase == PipelinePhase.running;

  Future<void> renameAll() async {
    if (_inFlight || pipelineBusy(_ref.read(pipelineControllerProvider))) return;
    _inFlight = true;
    if (!await cloudNamingAllowed()) {
      state = const EventVlmState(localSkipped: true);
      debugPrint('[album-evlm] 本地模式跳过云端命名');
      _inFlight = false;
      return;
    }
    state = const EventVlmState(phase: EventVlmPhase.running, stage: 'clusters');
    debugPrint('[album-evlm] start');
    try {
      final db = await _ref.read(appDatabaseProvider.future);

      // 预载（C 阶段用，循环内零 SQL）。
      final metaOf = {
        for (final m in db.photoMeta.listAll()) m.id: m,
      };
      final (tagOf, ocrOf) = liveContextOf(db, metaOf);

      // ── 阶段 A：簇 VLM 命名（2026-09-29 抽为 nameUnnamedClusters）──
      final (cDone, cFailed) = await _nameUnnamedClusters(db, tagOf, ocrOf, metaOf);

      // ── 阶段 B：事件 rebuild（吃进新簇名，兜底链升级）──
      await _ref.read(eventControllerProvider.notifier).rebuild();
      if (_ref.read(eventControllerProvider).error != null) {
        // 已落库的名字照常刷新；重建失败单独入账，不用「全部完成」冒充。
        final last = state;
        state = EventVlmState(
          phase: EventVlmPhase.error,
          stage: last.stage,
          done: last.done,
          total: last.total,
          failed: last.failed + 1,
          skipped: last.skipped,
        );
        _ref.read(libraryVersionProvider.notifier).bump();
        return;
      }

      // ── 阶段 C：事件 VLM 命名 ──
      final events = db.eventDao.listEvents();
      if (events.isEmpty) {
        _finish(cDone, cFailed, 0, 0, 0);
        return;
      }

      // 成员预载（事件→照片）：photo_event 在软删后保留行，只取存活成员，
      // 已删照片的 OCR/标签不进云端 prompt，也不虚增 n 与代表候选。
      final membersOf = <String, List<String>>{};
      for (final r in db.db
          .select('SELECT event_key, photo_id FROM photo_event')) {
        final pid = r['photo_id'] as String;
        if (!metaOf.containsKey(pid)) continue;
        membersOf.putIfAbsent(r['event_key'] as String, () => []).add(pid);
      }

      // v3 适配（2026-09-25）：多主题段跳过 VLM——杂拍段（花瓶/耳机/
      // 站牌案）起名注定以偏概全，段名已诚实化为日期；单主题段照常。
      // 跳过≠失败：不进批次不调 API，进度计入 skipped。
      final clOfPid = {
        for (final r in db.db.select('SELECT photo_id, cluster_id FROM photo_cluster'))
          if (metaOf.containsKey(r['photo_id'] as String))
            r['photo_id'] as String: r['cluster_id'] as String,
      };
      final clNames = {
        for (final c in db.clusterDao.listAll()) c.clusterId: c.name,
      };
      final todoEvents = <EventRow>[];
      var skipped = 0;
      for (final e in events) {
        final members = (membersOf[e.eventKey] ?? const []).toList()..sort();
        final themes = segmentThemes(
          memberPids: members,
          clusterOf: (p) => clOfPid[p],
          tagOf: tagOf,
          clusterNames: clNames,
        );
        if (isMultiTheme(themes)) {
          skipped++;
          continue;
        }
        todoEvents.add(e);
      }
      debugPrint('[album-evlm] 多主题段跳过 $skipped 个（日期名，不耗 API）');

      state = EventVlmState(
        phase: EventVlmPhase.running,
        stage: 'events',
        done: cDone,
        total: cDone + todoEvents.length,
        skipped: skipped,
      );

      final namer = EventVlmNamer(kind: VlmNamerKind.event);
      var eDone = 0;
      var eFailed = 0;
      final t0 = DateTime.now();

      // 分批并发（AppConfig.eventVlmConcurrency 当前 32；Dart 无 Semaphore）。
      const batchN = AppConfig.eventVlmConcurrency;
      for (var s = 0; s < todoEvents.length; s += batchN) {
        final batch = todoEvents.sublist(
            s, (s + batchN).clamp(0, todoEvents.length));
        final results = await Future.wait(
          [for (final e in batch) _renameOne(e, membersOf, tagOf, ocrOf, metaOf, db, namer)],
          eagerError: false,
        );
        for (final ok in results) {
          if (ok) {
            eDone++;
          } else {
            eDone++;
            eFailed++;
          }
        }
        state = EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'events',
          done: cDone + eDone,
          total: cDone + todoEvents.length,
          failed: eFailed,
          skipped: skipped,
        );
        debugPrint(
            '[album-evlm] events $eDone/${todoEvents.length} failed=$eFailed skipped=$skipped');
      }

      // ── 阶段 D：事件索引重建 ──
      // 事件索引同步（2026-09-16 修复）：改名后 event_index 仍是旧名
      // 向量，事件级检索命不中新名。名变 → hash 变 → 全量重嵌（与管线
      // evtidx 步同口径）；失败不回滚名字（仅日志），下次管线自然补上。
      // 阶段 A/B 的簇名与事件重建都会改变索引内容；不能只看阶段 C 成功数。
      if (eventVlmShouldRebuildIndex(
          cDone: cDone, eDone: eDone, eFailed: eFailed, skipped: skipped)) {
        state = EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'evtidx',
          done: cDone + eDone,
          total: cDone + todoEvents.length,
          failed: eFailed,
          skipped: skipped,
        );
        try {
          final embedder = TongyiEmbeddingClient();
          final n = await EventIndexService(db, embedder).rebuild();
          debugPrint('[album-evlm] evtidx 重建 $n 条');
        } catch (e) {
          debugPrint('[album-evlm] evtidx 重建失败（不影响改名结果）: $e');
        }
      }

      final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
      debugPrint(
          '[album-evlm] done clusters=$cDone events=${eDone - eFailed} failed=$eFailed skipped=$skipped 耗时${secs.toStringAsFixed(0)}s');
      _finish(cDone, cFailed, eDone, eFailed, todoEvents.length,
          skipped: skipped);
    } catch (e) {
      debugPrint('[album-evlm] error $e');
      // #386（2026-11-14）：兜底 error 不清进度——终态保留最后已知的
      // done/total/skipped/stage（阶段保真），本次异常计为 +1 失败；
      // 覆盖式清零会让设置页进度回退成 0/0（假 stuck）。
      final last = state;
      state = EventVlmState(
        phase: EventVlmPhase.error,
        stage: last.stage,
        done: last.done,
        total: last.total,
        failed: last.failed + 1,
        skipped: last.skipped,
      );
      _ref.read(libraryVersionProvider.notifier).bump();
    } finally {
      _inFlight = false;
    }
  }

  /// 终态：任一阶段失败即报 error（绝不把零命名说成完成），已落库的
  /// 名字无论成功/异常都刷新库版本，供分类页与检索页立刻看见。
  void _finish(int cDone, int cFailed, int eDone, int eFailed, int eTotal,
      {int skipped = 0}) {
    final failed = cFailed + eFailed;
    state = EventVlmState(
      phase: failed > 0 ? EventVlmPhase.error : EventVlmPhase.done,
      done: cDone + eDone,
      total: cDone + eTotal,
      failed: failed,
      skipped: skipped,
    );
    _ref.read(libraryVersionProvider.notifier).bump();
  }

  /// 阶段 A 抽取（2026-09-29）：命名全部「未名且 ≥2 张」簇（VLM 看图）。
  /// 管线命名段尾部默认调用（VLM 命名默认化）；renameAll 阶段 A 同源。
  /// 返回 (成功数, 失败数)。进度经 state（stage='clusters'）上报。
  Future<(int, int)> nameUnnamedClusters() async {
    if (_inFlight) return (0, 0);
    _inFlight = true;
    try {
      if (!await cloudNamingAllowed()) {
        state = const EventVlmState(localSkipped: true);
        debugPrint('[album-evlm] 本地模式跳过云端命名');
        return (0, 0);
      }
      final db = await _ref.read(appDatabaseProvider.future);
      final metaOf = {for (final m in db.photoMeta.listAll()) m.id: m};
      final (tagOf, ocrOf) = liveContextOf(db, metaOf);
      final (done, failed) =
          await _nameUnnamedClusters(db, tagOf, ocrOf, metaOf);
      // 管线独立调用：终态必须诚实，且不能冒充 renameAll 的运行中态。
      state = EventVlmState(
        phase: failed > 0 ? EventVlmPhase.error : EventVlmPhase.done,
        done: done,
        total: done + failed,
        failed: failed,
      );
      _ref.read(libraryVersionProvider.notifier).bump();
      return (done, failed);
    } catch (e) {
      debugPrint('[album-evlm] 簇命名异常: $e');
      // #386 同构（2026-11-14）：兜底 error 不清进度——终态保留最后已知
      // 的 done/total/skipped/stage（阶段保真），本次异常计为 +1 失败；
      // 覆盖式清零会让设置页进度回退成 0/0（假 stuck）且丢历史 failed。
      final last = state;
      state = EventVlmState(
        phase: EventVlmPhase.error,
        stage: last.stage,
        done: last.done,
        total: last.total,
        failed: last.failed + 1,
        skipped: last.skipped,
      );
      return (0, 1);
    } finally {
      _inFlight = false;
    }
  }

  Future<(int, int)> _nameUnnamedClusters(
    AppDatabase db,
    Map<String, int> tagOf,
    Map<String, String> ocrOf,
    Map<String, PhotoMeta> metaOf,
  ) async {
    final allClusters = db.clusterDao.listAll();
    final membersOfCid = <String, List<String>>{};
    for (final r
        in db.db.select('SELECT photo_id, cluster_id FROM photo_cluster')) {
      final pid = r['photo_id'] as String;
      if (!metaOf.containsKey(pid)) continue;
      membersOfCid.putIfAbsent(r['cluster_id'] as String, () => []).add(pid);
    }
    final todoClusters = [
      for (final c in allClusters)
        if ((c.name == null || c.name!.isEmpty) &&
            (membersOfCid[c.clusterId]?.length ?? 0) >= 2)
          c,
    ];
    if (todoClusters.isEmpty) return (0, 0);
    final cNamer = EventVlmNamer(kind: VlmNamerKind.cluster);
    var cDone = 0;
    var cFailed = 0;
    const batchN = AppConfig.eventVlmConcurrency;
    for (var s = 0; s < todoClusters.length; s += batchN) {
      final batch = todoClusters.sublist(
          s, (s + batchN).clamp(0, todoClusters.length));
      await Future.wait(batch.map((c) async {
        try {
          final members = membersOfCid[c.clusterId]!;
          final reps = pickClusterReps(members, metaOf,
              tagOf: tagOf, preferredId: db.clusterDao.repOf(c.clusterId))
              .where(metaOf.containsKey)
              .toList();
          final images = <List<int>>[
            for (final pid in reps) ?thumbBytesOf(metaOf, pid),
          ];
          if (images.isEmpty) {
            cFailed++;
            return;
          }
          final tagsLabel = clusterTagsLabel(members, tagOf);
          final ocrLabel = clusterOcrLabel(members, ocrOf);
          final name = await cNamer.nameEvent(
              repImages: images, n: members.length,
              tagsLabel: tagsLabel, ocrLabel: ocrLabel);
          // #39（2026-11-13）：模型输出不可信，控制符剥净再落库；空结果
          // 按失败处理保留旧名。
          final safe = sanitizeVlmName(name);
          if (safe != null) {
            db.clusterDao.setName(c.clusterId, safe, nameSrc: 'auto');
            cDone++;
          } else {
            cFailed++;
          }
        } catch (_) {
          cFailed++; // 单簇失败不中断批次，但终态必须计入失败
        }
      }), eagerError: false);
      state = EventVlmState(
        phase: EventVlmPhase.running,
        stage: 'clusters',
        done: cDone,
        total: todoClusters.length,
        failed: cFailed,
      );
      debugPrint('[album-evlm] clusters $cDone/${todoClusters.length} failed=$cFailed');
    }
    // 只回计数，不写终态：终态由 renameAll 或管线入口统一收口，
    // 否则阶段 A 会把仍在跑阶段 C 的全局 state 误写成 done（双开竞态）。
    return (cDone, cFailed);
  }

  /// 单事件命名。成功写库返回 true；任何失败返回 false（保留旧名）。
  Future<bool> _renameOne(
    EventRow e,
    Map<String, List<String>> membersOf,
    Map<String, int> tagOf,
    Map<String, String> ocrOf,
    Map<String, PhotoMeta> metaOf,
    AppDatabase db,
    EventVlmNamer namer,
  ) async {
    try {
      final memberIds = (membersOf[e.eventKey] ?? const []).toList()..sort();
      if (memberIds.isEmpty) return false;

      // 代表：使用共享 helper（与簇命名共用逻辑）。
      final reps = pickClusterReps(memberIds, metaOf, tagOf: tagOf)
          .where(metaOf.containsKey)
          .toList();

      // 代表图 bytes（thumb 已在扫描期生成）。
      final images = <List<int>>[
        for (final pid in reps) ?thumbBytesOf(metaOf, pid),
      ];
      if (images.isEmpty) return false;

      // 上下文标签：共享 helper（tagOf 已在 renameAll 预载，循环内零 SQL）。
      final tagsLabel = clusterTagsLabel(memberIds, tagOf);

      // OCR 摘录：使用共享 helper。
      final ocrLabel = clusterOcrLabel(memberIds, ocrOf);

      final dateLabel = _dateLabelOf(e.startMs);
      // #39（2026-11-13）：模型输出不可信，持久前剥控制符；空结果=失败
      // 保留旧名（sanitizer 含 null/空白拒绝，原 isEmpty 分支并入）。
      final name = sanitizeVlmName(await namer.nameEvent(
        repImages: images,
        dateLabel: dateLabel,
        n: memberIds.length,
        tagsLabel: tagsLabel,
        ocrLabel: ocrLabel,
      ));
      if (name == null) return false;
      db.eventDao.updateName(e.eventKey, name);
      final hit = db.db.select(
          'SELECT name FROM event WHERE event_key = ?', [e.eventKey]);
      return hit.isNotEmpty && hit.first['name'] == name;
    } catch (_) {
      return false;
    }
  }

  String _dateLabelOf(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.year}年${d.month}月${d.day}日';
  }
}

/// 阶段 D 门槛：阶段 A 簇名、阶段 B 事件重建、阶段 C 改名或跳过态都会
/// 改变索引行；只看阶段 C 成功数会让新簇名留着旧事件索引。
bool eventVlmShouldRebuildIndex({
  required int cDone,
  required int eDone,
  required int eFailed,
  required int skipped,
}) =>
    cDone > 0 || eDone - eFailed > 0 || skipped > 0;

/// VLM 返回名持久前校验（#39，2026-11-13）：模型输出是不可信文本，
/// 控制符/换行会伪造记录结构——剥掉后落库；空结果按失败处理保留旧名。
/// namer 侧的 JSON-only 解析门在 event_vlm_namer.dart（不在本文件面）。
String? sanitizeVlmName(String? name) {
  if (name == null) return null;
  final cleaned = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  return cleaned.isEmpty ? null : cleaned;
}

/// 只从存活照片构造云端上下文：两条全表预载都按 metaOf 的
/// deleted=0 名单过滤，回收站内容不进任何云端 prompt。
/// ponytail: 顶层纯函数只为可测性导出；生产路径不新增状态。
(Map<String, int>, Map<String, String>) liveContextOf(
    AppDatabase db, Map<String, PhotoMeta> metaOf) {
  final tagOf = <String, int>{
    for (final t in db.photoTag.listAll())
      if (metaOf.containsKey(t.photoId)) t.photoId: t.mainTag,
  };
  final ocrOf = <String, String>{
    for (final o in db.ocrMeta.listAll())
      if (metaOf.containsKey(o.photoId)) o.photoId: o.text,
  };
  return (tagOf, ocrOf);
}

/// 共享 helper：代表图 thumb bytes（thumb 已在扫描期生成）。
/// 无 thumbPath/空路径/文件不存在 → null；否则 existsSync+readAsBytesSync。
List<int>? thumbBytesOf(Map<String, PhotoMeta> metaOf, String pid) {
  final tp = metaOf[pid]?.thumbPath;
  if (tp == null || tp.isEmpty) return null;
  final f = File(tp);
  if (!f.existsSync()) return null;
  return f.readAsBytesSync();
}

/// 共享 helper：代表选择（簇/事件共用）。
/// 策略：preferredId（簇=repOf 质心最近成员）优先；tag 多数派成员次优
/// （错标时 VLM 看图自纠），多数派内取时间序首/中/尾，去重 ≤ eventVlmMaxReps。
/// 池不足时从剩余成员补位。
List<String> pickClusterReps(
  List<String> memberIds,
  Map<String, PhotoMeta> metaOf, {
  Map<String, int>? tagOf,
  String? preferredId,
}) {
  // tag 多数派（若无 tagOf 则跳过）。
  final tagCounts = <int, int>{};
  if (tagOf != null) {
    for (final pid in memberIds) {
      final t = tagOf[pid];
      if (t != null) tagCounts[t] = (tagCounts[t] ?? 0) + 1;
    }
  }
  var majorityTag = -1;
  var maxC = 0;
  for (final en in tagCounts.entries) {
    if (en.value > maxC) {
      maxC = en.value;
      majorityTag = en.key;
    }
  }

  // 按时间序排序。
  DateTime? timeOf(String pid) => metaOf[pid]?.exifTime;
  final sorted = memberIds.toList()
    ..sort((a, b) => (timeOf(a)?.millisecondsSinceEpoch ?? 0)
        .compareTo(timeOf(b)?.millisecondsSinceEpoch ?? 0));

  // 收编序：preferredId（簇 repOf）→ 多数派池首/中/尾 → 全成员首/中/尾。
  final reps = <String>[];
  if (preferredId != null && memberIds.contains(preferredId)) {
    reps.add(preferredId);
  }
  final pool = majorityTag >= 0 && tagOf != null
      ? sorted.where((pid) => tagOf[pid] == majorityTag).toList()
      : sorted;
  if (pool.isNotEmpty) {
    reps.add(pool.first);
    if (pool.length >= 3) reps.add(pool[pool.length ~/ 2]);
    reps.add(pool.last);
  }
  // 去重截断 ≤ eventVlmMaxReps。
  final dedup = <String>[];
  for (final pid in reps) {
    if (dedup.length >= AppConfig.eventVlmMaxReps) break;
    if (!dedup.contains(pid)) dedup.add(pid);
  }
  if (dedup.length < AppConfig.eventVlmMaxReps) {
    for (final pid in sorted) {
      if (dedup.length >= AppConfig.eventVlmMaxReps) break;
      if (!dedup.contains(pid)) dedup.add(pid);
    }
  }
  return dedup;
}

/// 共享 helper：簇/事件标签统计（按成员 main_tag 计数，top3）。
/// 返回 "标签名x计数" 空格分隔（如 "宠物x8 人物x2"）；单一来源 kMainTagNames。
String clusterTagsLabel(
  List<String> memberIds,
  Map<String, int> tagOf,
) {
  final tagCounts = <int, int>{};
  for (final pid in memberIds) {
    final t = tagOf[pid];
    if (t != null) tagCounts[t] = (tagCounts[t] ?? 0) + 1;
  }
  final sorted = tagCounts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return sorted
      .take(3)
      .map((en) =>
          '${en.key < kMainTagNames.length ? kMainTagNames[en.key] : en.key}x${en.value}')
      .join(' ');
}

/// 共享 helper：OCR 摘录（簇/事件共用）。
/// 返回前 6 条非空文本（每条≤60 字，换行→空格），" | " 分隔。
String clusterOcrLabel(
  List<String> memberIds,
  Map<String, String> ocrOf,
) {
  final ocrParts = <String>[];
  for (final pid in memberIds) {
    if (ocrParts.length >= 6) break;
    final t = ocrOf[pid];
    if (t == null || t.trim().length < 4) continue;
    final flat = t.replaceAll('\n', ' ').trim();
    ocrParts.add(flat.length <= 60 ? flat : flat.substring(0, 60));
  }
  return ocrParts.join(' | ');
}