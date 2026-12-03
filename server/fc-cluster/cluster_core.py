#!/usr/bin/env python3
"""fc_cluster 核心算法：三域质心合并聚类。

从 fc_cluster_port.py（T0 优化版）复制，移除未使用的 normalize_batch/centroid_of。
算法与 Dart 生产逐位对齐（见 fc-cluster-plan.md §1.1）。

Port semantics EXACTLY as Dart source:
- lib/features/classify/domain_cluster.dart: centroidCluster, buildSessionIds
- lib/features/classify/cluster_service.dart: pruneDriftedDomainClusters
- lib/features/classify/cluster_controller.dart: computeClusters orchestration

Uses np.float32 throughout where Dart uses Float32List.
"""

from typing import List, Dict, Optional
import os
import time
import numpy as np


# ponytail: fixed row chunk; worst uninterruptible chunk grows with n/host speed.
# Tune CLUSTER_COS_CHUNK_ROWS for tighter short budgets; add an n² preflight if
# the row chunk alone becomes too coarse on much larger hosts/domains.
_COS_CHUNK_ROWS = max(1, int(os.environ.get('CLUSTER_COS_CHUNK_ROWS', '32')))


class BudgetExceeded(Exception):
    """域内计算越过预算死线；该域无完整结果，不可进 partial。"""


def _check_deadline(deadline: Optional[float]):
    """死线轮询：core 里所有长循环每轮调一次。"""
    if deadline is not None and time.monotonic() >= deadline:
        raise BudgetExceeded()


def normalize(v: np.ndarray) -> np.ndarray:
    """归一化向量至单位长度。零向量保持零。
    Dart: domain_cluster.dart:217-229 _normalize
    """
    n = np.sqrt(np.sum(v * v))
    if n == 0:
        return np.zeros_like(v)
    return v / n


def build_session_ids(
    ids: List[str],
    times_ms: Dict[str, Optional[int]],
    gap_min: int = 30,
) -> List[Optional[int]]:
    """按时间间隔构建会话链 ID。
    Dart: domain_cluster.dart:258-284 buildSessionIds
    """
    order = list(range(len(ids)))
    order.sort(key=lambda i: (
        1 if times_ms.get(ids[i]) is None else 0,
        times_ms.get(ids[i]) if times_ms.get(ids[i]) is not None else 0,
        i
    ))

    out = [None] * len(ids)
    cur = -1
    prev = None

    for i in order:
        t = times_ms.get(ids[i])
        if t is None:
            continue
        if prev is not None and t - prev > gap_min * 60000:
            cur += 1
        if cur < 0:
            cur = 0
        out[i] = cur
        prev = t

    return out


def centroid_cluster_legacy(
    ids, vectors, merge_cos, session_ids=None, session_cos=None,
    merge_guard_delta=None, deadline=None,
):
    """TEST-ONLY reference: the pre-incremental implementation (v1).

    Kept verbatim from the deployed v1 package so selftest parity has an
    independent oracle. NEVER called by production code. Do not optimize it:
    changing this function silently invalidates the parity test.
    """
    assert len(ids) == len(vectors)
    if session_ids is not None:
        assert len(session_ids) == len(ids)
    if not ids:
        return []
    use_session = session_ids is not None and session_cos is not None
    n = len(ids)
    _check_deadline(deadline)
    orig_vecs = np.stack(vectors)
    norms = np.stack([normalize(v) for v in vectors])
    groups = [[i] for i in range(n)]
    cents = norms.copy()
    sess = [None] * n
    if use_session:
        sess = [{sid} if sid is not None else None for sid in session_ids]
    blocked = np.zeros((n, n), dtype=bool)
    floor = min(merge_cos, session_cos) if use_session else merge_cos
    cos_matrix = np.empty((n, n), dtype=cents.dtype)
    for start_ in range(0, n, _COS_CHUNK_ROWS):
        _check_deadline(deadline)
        stop = min(start_ + _COS_CHUNK_ROWS, n)
        upper_left = cents[start_:stop] @ cents[:stop].T
        cos_matrix[start_:stop, :start_] = upper_left[:, :start_]
        cos_matrix[start_:stop, start_:stop] = upper_left[:, start_:stop]
        cos_matrix[:start_, start_:stop] = upper_left[:, :start_].T
    while len(groups) > 1:
        _check_deadline(deadline)
        k = len(cents)
        cos_masked = cos_matrix.copy()
        np.fill_diagonal(cos_masked, -np.inf)
        if k > 1:
            cos_masked[np.tril_indices(k, k=-1)] = -np.inf
        if blocked[:k, :k].any():
            cos_masked[blocked[:k, :k]] = -np.inf
        best_a = best_b = None
        best_s = floor
        while True:
            _check_deadline(deadline)
            flat_idx = int(np.argmax(cos_masked))
            i, j = divmod(flat_idx, k)
            s = cos_masked[i, j]
            if s <= floor:
                break
            eligible = s > merge_cos
            if not eligible and use_session:
                if sess[i] is not None and sess[j] is not None and sess[i] & sess[j]:
                    eligible = True
            if eligible:
                best_s, best_a, best_b = s, i, j
                break
            cos_masked[i, j] = -np.inf
        if best_a is None or best_b is None:
            break
        a, b = best_a, best_b
        if merge_guard_delta is not None:
            via_merge_gate = best_s > merge_cos
            guard_floor = (merge_cos if via_merge_gate else session_cos) - merge_guard_delta
            pair_dots = norms[groups[a]] @ norms[groups[b]].T
            min_pair_dot = float(pair_dots.min())
            if min_pair_dot < guard_floor:
                blocked[a, b] = blocked[b, a] = True
                continue
        groups[a].extend(groups[b])
        groups.pop(b)
        if use_session:
            sa, sb = sess[a], sess.pop(b)
            sess[a] = None if (sa is None and sb is None) else (sa or set()) | (sb or set())
        blocked[a, :k] |= blocked[b, :k]
        blocked[:k, a] |= blocked[:k, b]
        blocked[a, a] = False
        blocked[a, b] = False
        blocked[b, a] = False
        blocked[b, b] = False
        cents = np.delete(cents, b, axis=0)
        blocked = np.delete(blocked, b, axis=0)
        blocked = np.delete(blocked, b, axis=1)
        new_a = a - 1 if a > b else a
        new_cent = np.mean(orig_vecs[groups[new_a]], axis=0)
        cents[new_a] = normalize(new_cent)
        cos_matrix = np.delete(cos_matrix, b, axis=0)
        cos_matrix = np.delete(cos_matrix, b, axis=1)
        cos_matrix[new_a, :] = cents[new_a] @ cents.T
        cos_matrix[:, new_a] = cos_matrix[new_a, :]
    order = sorted(range(len(groups)), key=lambda i: (-len(groups[i]), groups[i][0]))
    return [{'clusterId': str(m), 'members': [ids[kk] for kk in groups[idx]]}
            for m, idx in enumerate(order)]


def centroid_cluster(
    ids: List[str],
    vectors: List[np.ndarray],
    merge_cos: float,
    session_ids: Optional[List[Optional[int]]] = None,
    session_cos: Optional[float] = None,
    merge_guard_delta: Optional[float] = None,
    deadline: Optional[float] = None,
) -> List[Dict]:
    """贪心质心合并聚类（v2：单矩阵 + 固定索引空间增量，无 np.delete）。

    Dart: domain_cluster.dart:67-215 centroidCluster

    ponytail: n² float32 = 100MB@5k / 400MB@10k；>20k 需分块评分/溢出到
    磁盘，当前实现到 ~20k 即内存墙，升级路径=分块候选表或按域切片多次跑。
    """
    assert len(ids) == len(vectors)
    if session_ids is not None:
        assert len(session_ids) == len(ids)
    if not ids:
        return []

    use_session = session_ids is not None and session_cos is not None
    n = len(ids)
    _check_deadline(deadline)
    orig_vecs = np.stack(vectors)  # (n, d) 原始向量（质心用）
    norms = np.stack([normalize(v) for v in vectors])  # (n, d) 归一化
    groups = [[i] for i in range(n)]  # 活簇；死簇保留空列表占位，索引恒 0..n-1
    cents = norms.copy()  # (n, d) 第 i 行=簇 i 的质心（单位向量）
    sess = [None] * n
    if use_session:
        sess = [{sid} if sid is not None else None for sid in session_ids]
    blocked = np.zeros((n, n), dtype=bool)
    floor = min(merge_cos, session_cos) if use_session else merge_cos

    # 唯一的余弦矩阵：上三角为真值，对角+下三角建完立即置 -inf 并恒保持。
    # 初始建矩阵保留原分块 matmul 与逐块死线检查，逐格值与旧版逐位一致。
    cos = np.empty((n, n), dtype=cents.dtype)
    for start in range(0, n, _COS_CHUNK_ROWS):
        _check_deadline(deadline)
        stop = min(start + _COS_CHUNK_ROWS, n)
        upper_left = cents[start:stop] @ cents[:stop].T
        # Upper triangle only: the diagonal and the lower triangle are never
        # read; writing them here would need an extra n^2 index transient.
        cos[start:stop, :start] = -np.inf
        cos[start:stop, start:stop] = upper_left[:, start:stop]
        cos[:start, start:stop] = upper_left[:, :start].T
        np.fill_diagonal(cos[start:stop, start:stop], -np.inf)

    # 每行当前最优 (值, 列)。行按 argmax 弹出后惰性校验；合并 survivor a 后只
    # 更新受影响的 O(k) 个格（a 行全列 + 各 r<a 的 (r,a) 列），不整表复制。
    # ponytail: 行 a 死亡后其 rowmax 可能暂留旧值；弹出时用 live/cos 双校验拦截。
    rowmax = np.full(n, -np.inf, dtype=np.float32)
    rowarg = np.zeros(n, dtype=np.int64)
    # ponytail: 维护 compact=紧凑活簇索引序列；旧版全表 argmax 的行优先顺序
    # 就是 compact 顺序。每轮只 O(k) 更新，整表只在初始化构造一次。
    compact_order = list(range(n))
    pos_of = list(range(n))  # fixed index -> compact position，b 删除后 O(k) 平移
    def recompute_row(i, p=None):
        if not groups[i]:
            rowmax[i], rowarg[i] = -np.inf, i
            return
        if p is None:
            p = compact_order.index(i)  # 初始化各轮只走一次；调用点传 p 可省 O(k) 查找
        rest = compact_order[p + 1:]
        if not rest:
            rowmax[i], rowarg[i] = -np.inf, i
            return
        vals = cos[i, rest]
        j = rest[int(np.argmax(vals))]
        rowmax[i], rowarg[i] = cos[i, j], j

    for p, i in enumerate(compact_order):
        recompute_row(i, p)

    while True:
        _check_deadline(deadline)
        k = len(groups)
        live = np.flatnonzero([bool(groups[i]) for i in range(k)])
        if len(live) <= 1:
            break
        # 全局 argmax 前先剔死行与 rowmax<=floor 的行（-inf 全行 argmax 返 0 陷阱）。
        eligible_mask = rowmax[live] > floor
        if not eligible_mask.any():
            break
        cand = live[eligible_mask]
        # 最高值、同值取最小固定索引；np.argmax 取首个 = live 升序 = 索引升序。
        i = int(cand[int(np.argmax(rowmax[cand]))])
        j = int(rowarg[i])

        # 惰性校验：rowmax[i] 记录值若与矩阵现值不符，重算该行再选。
        if j >= k or not groups[j] or cos[i, j] != rowmax[i]:
            recompute_row(i)
            continue
        s = float(rowmax[i])
        if blocked[i, j]:
            cos[i, j] = cos[j, i] = -np.inf
            recompute_row(i)
            continue
        eligible = s > merge_cos
        if not eligible and use_session:
            si, sj = sess[i], sess[j]
            eligible = si is not None and sj is not None and bool(si & sj)
        if not eligible:
            cos[i, j] = cos[j, i] = -np.inf
            recompute_row(i)
            continue

        a, b = i, j
        if merge_guard_delta is not None:
            via_merge_gate = s > merge_cos
            guard_floor = (merge_cos if via_merge_gate else session_cos) - merge_guard_delta
            pair_dots = norms[groups[a]] @ norms[groups[b]].T
            min_pair_dot = float(pair_dots.min())
            if min_pair_dot < guard_floor:
                blocked[a, b] = blocked[b, a] = True
                continue  # 弹出时的 blocked 检查负责把该格 -inf 并重算该行

        # 合并 b 入 a；索引空间固定 k=n，b 永不 delete。
        groups[a].extend(groups[b])
        groups[b] = []
        if use_session:
            sa, sb = sess[a], sess[b]
            sess[a] = None if (sa is None and sb is None) else (sa or set()) | (sb or set())
            sess[b] = None
        blocked[a, :] |= blocked[b, :]
        blocked[:, a] |= blocked[:, b]
        blocked[a, a] = False

        # 新质心 = 原始向量均值再归一化（与旧版逐位同序）。
        cents[a] = normalize(np.mean(orig_vecs[groups[a]], axis=0))

        # 镜像新行/列：一次 matvec（BLAS），下三角/对角恒 -inf。
        # v_i = cents[a]·cents[i]——与旧版逐行点积同序逐位一致。
        cos[b, :] = -np.inf
        cos[:, b] = -np.inf
        # 与旧版逐位对齐：按旧版 np.delete 后的紧凑活簇顺序重算 survivor 行/列。
        # rowarg 是固定索引；b 死亡后只有 rowarg==b 的行需要重选（tie 首个
        # 最大值可能因 b 消失而前移），其余行的行最优目标不变。
        # ponytail: 每轮 O(k)；精确 tie 若令候选行暴增会退化，遇性能回归改向量化。
        pos_b = compact_order.index(b)
        newcompact = compact_order[:pos_b] + compact_order[pos_b + 1:]
        newpos_a = newcompact.index(a)
        live_arr = np.array(newcompact, dtype=np.int64)
        cents_live = cents[live_arr]
        all_v = cents_live @ cents_live[newpos_a]  # 旧版 cent[new_a] @ cents.T 同序
        vals = all_v.copy()
        vals[newpos_a] = -np.inf
        cos[a, live_arr] = vals
        cos[live_arr, a] = vals
        need_b = live_arr[rowarg[live_arr] == b]
        # (r,a) 上升/并列提前的行：survivor 质心变化可能让它成为行最优。
        # pos_of 必须先按旧紧凑序读（rose tie 用旧位置），再平移。
        before_a = live_arr[:newpos_a]
        vv = all_v[:newpos_a]
        oldarg = rowarg[before_a]
        in_range = (oldarg >= 0) & (oldarg < n)
        oldpos = np.full(len(before_a), -1, dtype=np.int64)
        if in_range.any():
            oldidx = oldarg[in_range]
            alive = np.array([bool(groups[r]) for r in oldidx])
            valid = in_range.copy()
            valid[np.where(in_range)[0][~alive]] = False
            if valid.any():
                oldpos[valid] = np.array([pos_of[int(r)] for r in oldarg[valid]],
                                         dtype=np.int64)
        rose = (vv > rowmax[before_a]) | (
            (vv == rowmax[before_a]) & ((oldpos < 0) | (newpos_a < oldpos)))
        rose_rows = before_a[rose]
        rowmax[rose_rows] = vv[rose]
        rowarg[rose_rows] = a
        compact_order.pop(pos_b)
        for pos in range(pos_b, len(compact_order)):
            pos_of[compact_order[pos]] = pos
        need = np.concatenate((need_b, rose_rows))
        for r in set(int(x) for x in need):
            recompute_row(r)
        recompute_row(a)


    order = list(range(n))
    order = [i for i in order if groups[i]]
    order.sort(key=lambda i: (-len(groups[i]), groups[i][0]))
    return [{'clusterId': str(m), 'members': [ids[kk] for kk in groups[idx]]}
            for m, idx in enumerate(order)]




def prune_drifted_domain_clusters(
    ids: List[str],
    vectors: List[np.ndarray],
    clusters: List[Dict],
    gate: float,
    min_size: int,
    deadline: Optional[float] = None,
) -> List[Dict]:
    """NN-cos 质量门：移除最近邻余弦低的成员。
    Dart: cluster_service.dart:437-537 pruneDriftedDomainClusters

    优化：向量化 NN-cos 计算。
    """
    assert len(ids) == len(vectors)

    id_to_idx = {pid: i for i, pid in enumerate(ids)}

    out = []

    for c in clusters:
        _check_deadline(deadline)  # 每簇一次（簇数可很大）
        if len(c['members']) < min_size:
            out.append(c)
            continue

        # 预归一化所有成员向量
        normalized_vectors = {}
        for pid in c['members']:
            vi = id_to_idx[pid]
            normalized_vectors[pid] = normalize(vectors[vi])

        mutable_members = list(c['members'])
        pruned_members = []

        changed = True
        while changed and len(mutable_members) >= min_size:
            _check_deadline(deadline)
            changed = False
            m = len(mutable_members)

            # 优化：向量化 NN-cos 计算
            V = np.stack([normalized_vectors[pid] for pid in mutable_members])
            C = V @ V.T
            np.fill_diagonal(C, -np.inf)
            nn_cos_arr = C.max(axis=1)

            min_nn = float(nn_cos_arr.min())
            if min_nn >= gate:
                break

            # 找所有具最小 NN-cos 的成员
            weakest_indices = np.where(np.abs(nn_cos_arr - min_nn) < 1e-10)[0].tolist()

            # 打破平局：photoId 升序比较
            weakest_indices.sort(key=lambda i: mutable_members[i])

            weakest_idx = weakest_indices[0]
            pruned_members.append(mutable_members[weakest_idx])
            mutable_members.pop(weakest_idx)
            changed = True

        if mutable_members:
            out.append({
                'clusterId': c['clusterId'],
                'members': mutable_members,
            })

        for pid in pruned_members:
            out.append({
                'clusterId': '__pruned__',
                'members': [pid],
            })

    return out


def compute_domain_emit(
    prefix: str,
    ids: List[str],
    vecs: Dict[str, np.ndarray],
    merge_cos: float,
    nn_cos_gate: float,
    nn_cos_min_size: int,
    session_ids: Optional[List[Optional[int]]] = None,
    session_cos: Optional[float] = None,
    merge_guard_delta: Optional[float] = None,
    deadline: Optional[float] = None,
) -> Dict:
    """单域编排：质心合并 -> 剪枝 -> 编号。
    Dart: cluster_controller.dart:201-259 computeDomainEmit
    """
    if not ids:
        return {
            'clusters': [],
            'nClusters': 0,
            'nSingles': 0,
        }

    out = centroid_cluster(
        ids=ids,
        vectors=[vecs[pid] for pid in ids],
        merge_cos=merge_cos,
        session_ids=session_ids,
        session_cos=session_cos,
        merge_guard_delta=merge_guard_delta,
        deadline=deadline,
    )

    out = prune_drifted_domain_clusters(
        ids=ids,
        vectors=[vecs[pid] for pid in ids],
        clusters=out,
        gate=nn_cos_gate,
        min_size=nn_cos_min_size,
        deadline=deadline,
    )

    out.sort(key=lambda c: (
        1 if c['clusterId'].startswith('__') else 0,
        c['clusterId']
    ))

    clusters = []
    n_clusters = 0
    n_singles = 0

    for i, c in enumerate(out):
        cid = f"{prefix}{(i + 1):04d}"
        n_clusters += 1
        if len(c['members']) == 1:
            n_singles += 1

        # 分区响应：返回 clusterId + 成员列表
        clusters.append({
            'clusterId': cid,
            'members': c['members'],
        })

    return {
        'clusters': clusters,
        'nClusters': n_clusters,
        'nSingles': n_singles,
    }


# ---- A3: near-dup pairs only (server never writes skip/代表) ---------------

def near_dup_pairs(ids, vectors, cos_min, deadline=None, chunk_rows=256):
    """返回 cos >= cos_min 的 (id_i, id_j) 对（输入序、i<j）。

    阈值从请求传入，服务端无硬编码；只回 pairs，代表选择/skip 合并留端上。
    分块只是内存/带宽优化，无 n 规模拒绝墙；每块查预算死线。
    """
    n = len(ids)
    if n < 2:
        return []
    mat = np.stack(vectors).astype(np.float32, copy=False)
    norms = np.sqrt(np.sum(mat * mat, axis=1))
    nz = norms > 0
    mat = np.where(nz[:, None], mat / np.where(nz[:, None], norms[:, None], 1), 0)
    rows = []
    step = max(1, int(chunk_rows))
    for start in range(0, n, step):
        _check_deadline(deadline)
        stop = min(n, start + step)
        block = mat[start:stop] @ mat.T
        ii, jj = np.where(block >= float(cos_min))
        for a, b in zip(ii.tolist(), jj.tolist()):
            gi, gj = start + a, b
            if gi >= gj:
                continue
            rows.append((ids[gi], ids[gj]))
    return rows
