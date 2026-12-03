/// S4b：OCR 文本 → 块规划 → 文本向量（v18 起双空间：主链 v3 表 +
/// text-embedding-v3；旧 doubao 表仅 v2 A/B 路径消费，本控制器不再写）。
/// 2026-09-27 起前置全文补嵌步（backfillOcrFullVecs → ocr_full_vec）。
///
/// 块规划对齐 P0 build_ocr_vec.py：≤500 字整段；>500 切 500 字不重叠块
/// （≤8 块）；追加文件名块（dir+stem 含 CJK 才加——扫描件类型信号在
/// 文件名不在内容词）。断点续跑：text_block_vec3 已有块跳过。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/app_database.dart';
import '../../data/embedding/text_emb_v3.dart';
import '../scan/ingest_controller.dart';
import 'ocr_text_blocks.dart';

/// 全文向量补嵌（2026-09-27 换 qwen3.7-text-embedding 标准版）：对
/// 「有 ocr_meta 文本但无 ocr_full_vec 行」的图取全文（截 1500 字）调
/// 文本 embedding（与块级同 client 同模型）写 ocr_full_vec。存量重嵌
/// 路径（v21 清表后自动补齐）+ 兜未来 FC 漏返回。
///
/// 幂等增量：已有行跳过。对全部有文本图补（非 td 也补）——doc 域聚类
/// 消费 carrier 判定在 ocrvec 之后，避免顺序耦合；量小无害。
/// 返回本轮新嵌张数。批失败不中断（缺行下轮补）。
Future<int> backfillOcrFullVecs(
  AppDatabase db,
  Future<List<Float32List>> Function(List<String>) embedBatch,
) async {
  final done = db.ocrFullVec.donePhotoIds();
  final todo = [
    for (final r in db.ocrMeta.listHasText())
      if (!done.contains(r.photoId)) r,
  ];
  if (todo.isEmpty) return 0;
  debugPrint('[album-ocrvec] 全文向量补嵌 ${todo.length} 张');
  const batchN = 20;
  for (var s = 0; s < todo.length; s += batchN) {
    final batch = todo.sublist(s, math.min(s + batchN, todo.length));
    try {
      final vecs = await embedBatch([
        for (final r in batch)
          r.text.length <= 1500 ? r.text : r.text.substring(0, 1500),
      ]);
      for (var i = 0; i < batch.length; i++) {
        db.ocrFullVec.upsert(batch[i].photoId, vecs[i]);
      }
    } catch (e) {
      debugPrint('[album-ocrvec] 全文补嵌 ERR batch $s: $e');
    }
  }
  return todo.length;
}

enum OcrVecPhase { idle, running, done, error }

class OcrVecState {
  const OcrVecState({
    this.phase = OcrVecPhase.idle,
    this.done = 0,
    this.total = 0,
  });

  final OcrVecPhase phase;
  final int done;
  final int total;

  OcrVecState copyWith({
    OcrVecPhase? phase,
    int? done,
    int? total,
  }) =>
      OcrVecState(
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
      );
}

class OcrVecController extends Notifier<OcrVecState> {
  String? _apiKey;

  @override
  OcrVecState build() => const OcrVecState();

  /// #401（注入 key 无生命周期）：调试通道注入的 key 会一直挂在 controller 上，
  /// 之后每轮 start() 都沿用它。start() 取走后即刻清空，用一次即失效。
  void setApiKey(String key) => _apiKey = key;

  Future<void> start({int? limit, bool backfillOnly = false}) async {
    if (state.phase == OcrVecPhase.running) return;
    final key = _apiKey;
    // #401：注入 key 只服务本轮，取走即清（与 VectorizeController 同制）。
    _apiKey = null;
    if (key == null || key.isEmpty) {
      state = const OcrVecState(phase: OcrVecPhase.error);
      return;
    }
    if (backfillOnly) {
      // D5/R9 补嵌专用分支：只补 FC 漏返的 ocr_full_vec，跳过全部块级
      // 规划/嵌入/dedup 拷贝（text_block_vec3 零写入）。R10 吞错契约：
      // backfillOcrFullVecs 只吞 per-batch 嵌入异常，DB/构造异常会外溢，
      // 故此处自带外层 try/catch——失败只记日志、终态恒 done（下轮自愈），
      // 绝不把 error 态带进管线。日志用独立签名，块级 `[album-ocrvec]
      // start` 仅供块级路径（E2E 断言其退役）。
      debugPrint('[album-ocrvec] backfill start');
      try {
        final db = await ref.read(appDatabaseProvider.future);
        final client = TextEmbV3Client(apiKey: key);
        await backfillOcrFullVecs(db, client.embedBatch);
      } catch (e) {
        debugPrint('[album-ocrvec] backfill 吞错不重抛: $e');
      }
      state = const OcrVecState(phase: OcrVecPhase.done);
      return;
    }
    debugPrint('[album-ocrvec] start');
    try {
      final db = await ref.read(appDatabaseProvider.future);
      final client = TextEmbV3Client(apiKey: key);
      // 前置步骤：全文向量补嵌（2026-09-27 换模后存量重嵌主路径）。
      await backfillOcrFullVecs(db, client.embedBatch);
      final metas = {for (final m in db.photoMeta.listAll()) m.id: m};
      final rows = db.ocrMeta.listHasText();
      final plan = <TextBlock>[];
      var nTdSkip = 0;
      for (final r in rows) {
        final m = metas[r.photoId];
        if (m == null) continue;
        // 契约§四（2026-09-23）：非文字主导图不进文本语料池——跳过
        // 全部块嵌入（省 API + 断新增噪声源）。跳过≠失败：块不进 plan
        // 即不进 todo/重试，断点续跑语义不变。
        if (!m.textDominant) {
          nTdSkip++;
          continue;
        }
        plan.addAll(planBlocks(
          photoId: r.photoId,
          text: r.text,
          dirName: m.dirName ?? '',
          fileName: _stemOf(m.path),
        ));
      }
      if (nTdSkip > 0) {
        debugPrint('[album-ocrvec] 跳过非文字主导 $nTdSkip 张');
      }
      final doneBlocks = db.textBlockVec3.doneBlockIds();
      final todoAll = plan
          .where((b) => !doneBlocks.contains(b.blockId))
          .take(limit ?? 1 << 30)
          .toList();
      debugPrint('[album-ocrvec] photos=${rows.length} blocks=${plan.length} '
          'done=${doneBlocks.length} todo=${todoAll.length}');

      // B9 stage2 扩展（P0 build_ocr_vec 无此层，端侧补：成员 OCR
      // 文本=代表（dedup_copy），规划出的块内容与代表完全一致，文本
      // 向量也相同 → 成员块不调 text embedding API，直接拷代表对应
      // 块向量。代表块缺失（尚未 embed）时成员留空，下轮补。
      final skipMap = db.dedupMerge.loadSkipMap();
      final todo = <TextBlock>[
        for (final b in todoAll)
          if (!skipMap.containsKey(b.photoId)) b,
      ];
      final nSkip = todoAll.length - todo.length;
      debugPrint('[album-ocrvec] dedup-pre: API=${todo.length} '
          '复制=$nSkip（块级继承代表）');

      // v18：批量嵌入。qwen 文本端点上限 20 行/批
      // （2026-09-13 切换；旧 25/批在 v3 上限 10 时会 400，切 flash 后
      // 上限 20 仍超——统一 20）。
      var done = 0;
      var failed = 0;
      const batchN = 20;
      for (var s = 0; s < todo.length; s += batchN) {
        final batch = todo.sublist(s, math.min(s + batchN, todo.length));
        try {
          final vecs = await client.embedBatch(
              [for (final b in batch) b.text]);
          for (var i = 0; i < batch.length; i++) {
            db.textBlockVec3.upsertBlock(batch[i].blockId, batch[i].photoId, vecs[i]);
          }
        } catch (e) {
          failed += batch.length;
          if (failed <= 3) {
            debugPrint('[album-ocrvec] ERR batch $s: $e');
          }
        }
        done += batch.length;
        state = state.copyWith(done: done, total: todo.length);
        debugPrint(
            '[album-ocrvec] progress $done/${todo.length} failed=$failed');
      }

      // B9 成员块拷代表向量：同 suffix（#b0/#b1/#name）一一对应。
      // 代表块内容与成员一致（文本同为代表 OCR 结果；dirName/stem
      // 不同会致 #name 块内容差异——拷贝前校验内容一致，不一致不拷
      // （保守，防跨目录组的文本向量污染））。
      final blockVecOf = db.textBlockVec3.loadAll();
      var vecCopied = 0;
      for (final e in skipMap.entries) {
        final member = e.key, keep = e.value;
        for (final pb in plan.where((b) => b.photoId == member)) {
          if (blockVecOf.containsKey(pb.blockId)) continue;
          final keepBlock = plan.firstWhere(
            (b) => b.photoId == keep && b.text == pb.text,
            orElse: () => pb,
          );
          final keepVec = blockVecOf[keepBlock.blockId];
          if (keepVec == null) continue;
          if (keepVec.$1 != keep) continue; // 结构防御
          db.textBlockVec3.upsertBlock(pb.blockId, member, keepVec.$2);
          vecCopied++;
        }
      }
      if (vecCopied > 0) {
        debugPrint('[album-ocrvec] dedup 复制 $vecCopied 块文本向量(来自代表)');
      }
      state = state.copyWith(
          phase: OcrVecPhase.done, done: done, total: todo.length);
      debugPrint('[album-ocrvec] done blocks=${db.textBlockVec3.countBlocks()} '
          'failed=$failed');
    } catch (e) {
      state = state.copyWith(phase: OcrVecPhase.error);
      debugPrint('[album-ocrvec] error $e');
    }
  }

  /// photo_meta.path 存 relativePath（'DCIM/'），无文件名可提——用
  /// dirName 的最后一段 + sha 前 8 作伪 stem（CJK 判定用 dirName）。
  String _stemOf(String relativePath) {
    final segs =
        relativePath.split('/').where((s) => s.isNotEmpty).toList();
    return segs.isEmpty ? '' : segs.last;
  }
}

final ocrVecControllerProvider =
    NotifierProvider<OcrVecController, OcrVecState>(OcrVecController.new);
