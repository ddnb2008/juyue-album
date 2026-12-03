/// 载体判定服务（2026-09-26 SO 载体分流，plan Task 4 / spec §2/§4/§5）。
///
/// 三层判定链落地：硬路由（零成本）> 目录兜底（dir_route 缓存）>
/// SO 文本判定。增量幂等（spec §5）：只判 carrier==null 且
/// text_dominant 的行——判定一次永不重算，唯一重入口是 OCR 重跑
/// 时 enrich 侧 clearCarrier。成本模型（spec §4）：每图至多一次 SO，
/// 目录级共享缓存（同目录零重查），已判/非 td 零调用。
///
/// fail-open（spec §6）：SO 挂（ask 返回 null）不落库，下轮管线
/// 自动重试；lowconf 是**有答案的低置信**，落库防重判。
library;

import 'package:flutter/foundation.dart';

import '../../core/db/app_database.dart';
import '../../data/llm/so_client.dart';
import 'carrier_router.dart';

class CarrierService {
  CarrierService(this.so);

  final SoClient so;

  /// 双开守卫（#200，2026-11-13）：classifyAll 非重入。四个调用点全在
  /// 管线内且不消费返回值，重复进入按 0 新判计，不重付 SO。
  bool _inFlight = false;

  /// 全量增量判定，返回本轮新判张数。
  Future<int> classifyAll(AppDatabase db) async {
    if (_inFlight) return 0;
    _inFlight = true;
    try {
      return await _classifyAllInner(db);
    } finally {
      _inFlight = false;
    }
  }

  Future<int> _classifyAllInner(AppDatabase db) async {
    final metas = db.photoMeta.listAll();

    // ---- 第 0.5 层：目录路由缓存预热（全部唯一 dir_name）----
    // pass（route=''，映射外选项或 conf<0.85）也落库防同名目录
    // 反复查询 SO；SO 挂不落缓存（下轮重试）。
    // 批量事务化背景见下方逐图层注释（18:56/18:58 真机二次 ANR）。
    // 2026-11-10 防饿死：每 50 次让出事件循环（continue 分支无 await）。
    final routes = db.photoMeta.loadDirRoutes();
    final pendingDirRoutes = <({String dirName, String route, double conf, String src})>[];
    // #97（2026-11-13）：SO 挂（null）是设计内 fail-open，但不再静默——
    // 计入 soFail，随终日志可见，便于区分「没活干」与「SO 一直挂」。
    var soFail = 0;
    try {
      for (var i = 0; i < metas.length; i++) {
        final m = metas[i];
        final dir = m.dirName?.trim() ?? '';
        if (dir.isEmpty || routes.containsKey(dir)) {
          // 真机输入分发超时 5001ms 主线程饿死（2026-11-10 取证）
          if (i > 0 && i % 50 == 0) await Future<void>.delayed(Duration.zero);
          continue;
        }
        // 批量 flush：HTTP await 前若累积≥500 条先落库，避免持事务跨 await
        if (pendingDirRoutes.length >= 500) {
          db.photoMeta.saveDirRouteBatch(pendingDirRoutes);
          pendingDirRoutes.clear();
        }
        final ans = await so.classifyDir(dir);
        if (ans == null) {
          soFail++;
          continue;
        }
        final route = routeDir(ans.route, ans.conf);
        final src = route.isEmpty ? 'pass' : 'so_v1';
        pendingDirRoutes.add((dirName: dir, route: route, conf: ans.conf, src: src));
        routes[dir] = (route, ans.conf, src);
        // 真机输入分发超时 5001ms 主线程饿死（2026-11-10 取证）
        if (i > 0 && i % 50 == 0) await Future<void>.delayed(Duration.zero);
      }
    } finally {
      // #377（2026-11-13）：预热中途抛异常也把已付费的 dir 判定落库，
      // 下轮不再重付；原「循环后单次 flush」并入本 finally。
      if (pendingDirRoutes.isNotEmpty) {
        db.photoMeta.saveDirRouteBatch(pendingDirRoutes);
      }
    }

    // ---- 逐图三层判定：carrier==null 且 td=true（增量幂等）----
    // 2026-11-10 18:56/18:58 真机二次 ANR 取证 - 主线程 sys≈9s=逐行 autocommit fsync；
    // H1 让出不治本；批量事务消 fsync 突发；绝不在 HTTP await 间持事务。
    // 累积-批量 flush：硬路由/目录缓存/SO 三分支统一攒 pending，
    // 每 500 条或循环结束 flush 一次（BEGIN→N UPDATE→COMMIT 单事务）。
    final counts = {'doc': 0, 'screen': 0, 'visual': 0, 'lowconf': 0};
    final pendingCarrier =
        <({String id, String carrier, double conf, String src})>[];

    /// 累积一条 carrier 判定（不立即写库），满 500 或 SO await 前 flush。
    void accumulate(String id, String carrier, double conf, String src) {
      pendingCarrier.add((id: id, carrier: carrier, conf: conf, src: src));
      counts[carrier] = (counts[carrier] ?? 0) + 1;
    }

    /// flush 累积的 carrier 批量到 DB（单事务，消 per-row fsync）。
    void flushCarrier() {
      if (pendingCarrier.isEmpty) return;
      db.photoMeta.updateCarrierBatch(pendingCarrier.toList());
      pendingCarrier.clear();
    }

    try {
      for (var i = 0; i < metas.length; i++) {
        final m = metas[i];
        if (m.carrier != null || !m.textDominant) {
          // 真机输入分发超时 5001ms 主线程饿死（2026-11-10 取证）
          // 硬路由/目录缓存分支无 await, 事件循环饿死
          if (i > 0 && i % 50 == 0) await Future<void>.delayed(Duration.zero);
          continue;
        }

        // 第 0 层：物理硬路由（不可推翻，conf=1）。
        final hard = routeHard(m.mediaSource.name);
        if (hard.isNotEmpty) {
          accumulate(m.id, hard, 1.0, 'hard_${m.mediaSource.name}');
          if (pendingCarrier.length >= 500) flushCarrier();
          // 硬路由分支无 await, 让出事件循环防饿死
          if (i > 0 && i % 50 == 0) await Future<void>.delayed(Duration.zero);
          continue;
        }

        // 第 0.5 层：目录兜底（缓存命中且生效——仅 doc/screen）。
        final cached = routes[m.dirName?.trim() ?? ''];
        if (cached != null &&
            (cached.$1 == 'doc' || cached.$1 == 'screen')) {
          accumulate(m.id, cached.$1, cached.$2, 'dir_so');
          if (pendingCarrier.length >= 500) flushCarrier();
          // 目录缓存分支无 await, 让出事件循环防饿死
          if (i > 0 && i % 50 == 0) await Future<void>.delayed(Duration.zero);
          continue;
        }

        // 第 1 层：SO 文本判定（ocr 前 200 字截断在 SoClient 内）。
        // classifyCarrier 空文本/SO 挂均返回 null——不落库下轮重试。
        // HTTP await 前若累积≥500 先 flush，避免持事务跨 await。
        if (pendingCarrier.length >= 500) flushCarrier();
        // #201（2026-11-13）：快照（listAll）后其他写手（enrich/另一轮）
        // 已分类的行不再重复消耗 SO——付费调用前重读一次现值。
        final fresh = db.photoMeta.findById(m.id);
        if (fresh == null || fresh.carrier != null || !fresh.textDominant) {
          continue;
        }
        final text = db.ocrMeta.get(m.id)?.text ?? '';
        final ans = await so.classifyCarrier(text);
        if (ans == null) {
          soFail++;
          continue;
        }
        // 硬/dir 已裁决返回，此处直调 routeSo 组合规则（resolveCarrier
        // 组合入口已删：硬/dir/null-SO 三分支生产不可达，§2.3 销案）；
        // lowconf 也落库（防重判），conf 用 SO 原始置信。
        final resolved = routeSo(ans.carrier, ans.conf, ans.isDoc);
        accumulate(m.id, resolved, ans.conf, 'so_v1');
      }
    } finally {
      // 异常中途退出也持久化已分类部分（原 autocommit 语义：写前的不丢）。
      // #380（2026-11-13）：flush 自身失败不得替换原始错误——吞掉并记
      // 日志，未落库部分留给下轮重判（fail-open）。
      try {
        flushCarrier();
      } catch (e) {
        debugPrint('[album-carrier] 收尾 flush 失败（保留原始错误，下轮重判）: $e');
      }
    }

    final n = counts.values.reduce((a, b) => a + b);
    debugPrint('[album-carrier] 新判 $n 张'
        '（doc ${counts['doc']} / screen ${counts['screen']}'
        ' / visual ${counts['visual']} / lowconf ${counts['lowconf']}'
        '${soFail > 0 ? ' / SO挂 $soFail' : ''}）');
    return n;
  }
}
