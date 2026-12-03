import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/embedding/tongyi_embedding.dart';
import '../scan/ingest_controller.dart';

/// 向量化阶段。
enum VectorizePhase { idle, running, done, error }

class VectorizeState {
  const VectorizeState({
    this.phase = VectorizePhase.idle,
    this.done = 0,
    this.total = 0,
    this.failed = const [],
    this.error,
  });

  final VectorizePhase phase;
  final int done;
  final int total;
  final List<String> failed;
  final String? error;

  VectorizeState copyWith({
    VectorizePhase? phase,
    int? done,
    int? total,
    List<String>? failed,
    String? error,
  }) =>
      VectorizeState(
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
        failed: failed ?? this.failed,
        error: error ?? this.error,
      );
}

/// S2 向量化控制器：photo_meta（未软删、有缩略图）逐图上云向量化，
/// 结果落 visual_vec。断点续跑（visual_vec 已有 photo_id 跳过）。
class VectorizeController extends Notifier<VectorizeState> {
  String? _apiKey;

  @override
  VectorizeState build() => const VectorizeState();

  /// 注入 key 覆盖（2026-09-19 MaaS 换模后默认 AppConfig.tongyiKey；
  /// 保留接口供调试通道）。未注入时用 AppConfig.tongyiKey 默认。
  ///
  /// #401（注入 key 无生命周期）：调试通道从 intent extra 拿到的 key 会
  /// 一直挂在本 controller 上，之后每一轮 start() 都沿用它——一次调试注入
  /// 变成进程级凭证覆盖。改为「用一次即清」：start() 取走后立刻置 null。
  void setApiKey(String key) => _apiKey = key;

  Future<void> start() async {
    if (state.phase == VectorizePhase.running) return;
    state = const VectorizeState(phase: VectorizePhase.running);
    debugPrint('[album-vec] start (MaaS tongyi 批量)');
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final metas = db.photoMeta.listAll();
      final store = db.visualVec;
      final doneIds = store.donePhotoIds();

      // 待办：未软删 + 有缩略图 + 未向量化。
      final todo = <({String photoId, File thumb})>[
        for (final m in metas)
          if (m.thumbPath != null && File(m.thumbPath!).existsSync())
            (photoId: m.id, thumb: File(m.thumbPath!)),
      ];
      debugPrint(
        '[album-vec] photos=${metas.length} vecDone=${doneIds.length} todo≈'
        '${todo.length - doneIds.length.clamp(0, todo.length)}',
      );

      // MaaS 托管无冷启动，无需预热（2026-09-19 换模）。
      // #401：注入的 key 只用这一轮，取走即清，避免变成进程级覆盖。
      final client = TongyiEmbeddingClient(apiKey: _apiKey);
      _apiKey = null;

      // B9 stage1 事前合并（P0 rebuild_doubao.py 消费 dedup_stage1.json
      // 同构）：skip 成员不调 API，代表向量入库后拷给成员（visual_vec
      // 全量形状不变，检索/聚类/去重零改动）。
      final skipMap = db.dedupMerge.loadSkipMapStage1();
      final reps = <({String photoId, File thumb})>[
        for (final it in todo)
          if (!skipMap.containsKey(it.photoId)) it,
      ];
      final nSkip = todo.length - reps.length;
      if (nSkip > 0) {
        debugPrint(
            '[album-vec] dedup-pre: API=${reps.length} 复制=$nSkip（来自代表）');
      }
      final failed = await client.embedAll(
        items: reps,
        doneIds: doneIds,
        onResult: (r) => store.upsert(r.photoId, r.vector),
        onProgress: (done, total) {
          state = state.copyWith(done: done, total: total + nSkip);
          if (done % 50 == 0 || done == total) {
            debugPrint('[album-vec] progress $done/$total (+$nSkip dedup复制)');
          }
        },
      );
      // 成员拷代表向量（代表的向量此刻已在库；代表失败则成员留空，
      // 下轮 runIfNeeded 重新驱动——幂等）。
      var copied = 0;
      for (final e in skipMap.entries) {
        final repVec = store.get(e.value);
        if (repVec != null) {
          store.upsert(e.key, repVec);
          copied++;
        }
      }
      if (copied > 0) debugPrint('[album-vec] dedup 复制 $copied 张向量(来自代表)');
      state = state.copyWith(
        phase: VectorizePhase.done,
        failed: failed,
      );
      debugPrint(
        '[album-vec] done total=${store.count()} failed=${failed.length}',
      );
    } catch (e) {
      state = state.copyWith(phase: VectorizePhase.error, error: e.toString());
      debugPrint('[album-vec] error $e');
    }
  }
}

final vectorizeControllerProvider =
    NotifierProvider<VectorizeController, VectorizeState>(
  VectorizeController.new,
);
