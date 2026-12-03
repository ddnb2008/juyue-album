#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fc_cluster：三域质心合并聚类 FC 函数。

独立函数，与 fc_enrich/fc_face 同构（同 token、同 handler 范式）。
端侧上传三域向量（doc/screen/visual）→ 服务端跑贪心质心合并 →
返回分区（clusterId -> member id list + nClusters/nSingles per domain）。
客户端在本地用纯函数重算质心/代表/memberCos——派生量分歧结构性消除。

协议：
  POST /cluster  (legacy full-vector, or pull:'v1')
    Authorization: Bearer <ENRICH_TOKEN>
    Content-Encoding: gzip
    Legacy body: {domains:[{prefix,ids,dim,vec(...),...}]}
    Pull body:   {pull:'v1', domains:[{prefix,ids,shas,dim,inline?,...}]}
    Response: gzip JSON {ok:true, domains:[{prefix, clusters:[{clusterId,members:[ids]}],
                nClusters, nSingles}]}
  POST /neardup
    Body: {ids:[...],shas:[...],cosMin:0.97,inline?:{id:{dim,vec}}}
    Response: {ok:true,pairs:[[id1,id2],...]}  (pairs only; 代表/skip 留端上)

  会话字段强配对：timesMs|sessionIds 与 sessionCos 必须同在或同缺；显式 null
  等同缺（默认 sessionGapMin=30）。空域同样校验全部必填字段，vec 必须为空串。

  GET /healthz
    返回 {ok:true, numpy:<version>, algo_sha8:<sha8 of cluster_core.py>}

环境变量：
  PORT=9000
  ENRICH_TOKEN（必填：缺/空 → /cluster 401；/healthz 不受鉴权恒 200）
  CLUSTER_MAX_BODY_MB=32（可选，gzip 后 body 上限）
  CLUSTER_BUDGET_S=90（可选，单请求 wall-clock 死线）
  CLUSTER_COS_CHUNK_ROWS=32（可选，初始余弦矩阵分块行数；见 cluster_core.py）
  ALIBABA_CLOUD_*（server-pull 模式必需：OSS 读 enrich 缓存；legacy inline 不需要）

纯标准库 + numpy，Python 3.10-3.12。
"""
import base64
import gzip
import hashlib
import hmac
import json
import os
import time
import zlib
from concurrent.futures import ThreadPoolExecutor, wait, FIRST_EXCEPTION
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Dict, Optional

# BLAS 线程数必须在 import numpy 之前设置（库加载时读取）
_CLUSTER_THREADS = int(os.environ.get('CLUSTER_THREADS', '1'))
os.environ['OPENBLAS_NUM_THREADS'] = str(_CLUSTER_THREADS)
os.environ['MKL_NUM_THREADS'] = str(_CLUSTER_THREADS)

import numpy as np

HERE = Path(__file__).resolve().parent

# 算法模块（同目录部署）
import cluster_core  # noqa: E402
import cache_pull  # noqa: E402 —— server-pull 只读 enrich 缓存

PORT = int(os.environ.get('PORT', '9000'))
# 无默认（fail-closed）：空 → /cluster 401
ENRICH_TOKEN = os.environ.get('ENRICH_TOKEN', '')

# body 上限（沿用现役 fc_enrich/fc_face 32MB 硬编码）
CLUSTER_MAX_BODY_MB = int(os.environ.get('CLUSTER_MAX_BODY_MB', '32'))
CLUSTER_MAX_BODY_BYTES = CLUSTER_MAX_BODY_MB * 1024 * 1024

# 单请求 wall-clock 死线（到点回 503 + 已算域，客户端回落端上）
CLUSTER_BUDGET_S = int(os.environ.get('CLUSTER_BUDGET_S', '90'))

# 算法指纹（部署验证用）
_ALGO_SHA8 = hashlib.sha256(
    (HERE / 'cluster_core.py').read_bytes()
).hexdigest()[:8]

# dim 白名单（计划 §2.1）
_VALID_DIMS = {768, 1024, 1152}

# sessionGapMin 缺省与显式 null 同义（默认 30 分钟）；单一取数口径，
# 避免「校验处默认 30、计算处 get(...,30) 拿到 None」的 500。
_DEFAULT_SESSION_GAP_MIN = 30


def _session_gap_min(dom: Dict) -> int:
    return dom.get('sessionGapMin') or _DEFAULT_SESSION_GAP_MIN


def _check_deadline_pull(deadline):
    """OSS 拉取阶段死线：复用 cluster_core.BudgetExceeded → 503 语义。"""
    if deadline is not None and time.monotonic() >= deadline:
        raise cluster_core.BudgetExceeded()


def _send_json(handler, code: int, obj: dict):
    """统一响应发送：Content-Length + 条件 Connection: close。

    keep-alive 守卫照抄现役 fc_enrich（.internal-notes/sdd/2026-11-07-fc-review/
    patches/fc_enrich/app.py:457-468,501-537）：提前返回未消费 body 时
    必须关连接，否则残留字节会被同连接下一请求的解析器当请求行吞掉。
    """
    body = json.dumps(obj).encode()
    handler.send_response(code)
    if getattr(handler, 'close_connection', False):
        handler.send_header('Connection', 'close')
    handler.send_header('Content-Type', 'application/json')
    handler.send_header('Content-Length', str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)


def _auth_gate(handler) -> bool:
    """鉴权门：Bearer token 恒时比较。返 True=通过，False=已回 401。"""
    auth = handler.headers.get('Authorization', '')
    if not auth.startswith('Bearer '):
        _send_json(handler, 401, {
            'ok': False,
            'error': 'missing or invalid Authorization header',
        })
        return False
    token = auth[7:]
    # ENRICH_TOKEN 空 → 401（fail-closed）；恒时比较用 bytes
    if not ENRICH_TOKEN:
        _send_json(handler, 401, {
            'ok': False,
            'error': 'server token not configured',
        })
        return False
    if not hmac.compare_digest(token.encode('utf-8'), ENRICH_TOKEN.encode('utf-8')):
        _send_json(handler, 401, {
            'ok': False,
            'error': 'invalid token',
        })
        return False
    return True


def _decode_body(handler) -> Optional[bytes]:
    """读 body + gzip 解码。超限 413、解码失败 400。

    解压上限 = CLUSTER_MAX_BODY_BYTES（同时覆盖压缩体和解压体）。
    """
    # 检查 Content-Length
    cl = handler.headers.get('Content-Length')
    if cl is None:
        _send_json(handler, 400, {
            'ok': False,
            'error': 'missing Content-Length',
        })
        return None

    try:
        content_length = int(cl)
    except (ValueError, TypeError):
        _send_json(handler, 400, {
            'ok': False,
            'error': f'invalid Content-Length: {cl!r}',
        })
        return None

    if content_length < 0:
        _send_json(handler, 400, {
            'ok': False,
            'error': 'Content-Length must be non-negative',
        })
        return None

    if content_length > CLUSTER_MAX_BODY_BYTES:
        _send_json(handler, 413, {
            'ok': False,
            'error': f'body too large (max {CLUSTER_MAX_BODY_MB}MB gzip)',
        })
        return None

    raw = handler.rfile.read(content_length)
    if len(raw) == content_length:
        handler.close_connection = False  # body 已消费干净，keep-alive 恢复

    # gzip 解码（带解压上限，防 zip bomb）。三种失败态必须分开：
    # 超限/未消费输入=413（炸弹）；流没到 eof=400（截断）；尾随字节=400（垃圾）。
    ce = handler.headers.get('Content-Encoding', '')
    if ce == 'gzip':
        try:
            dec = zlib.decompressobj(wbits=zlib.MAX_WBITS | 16)  # 16 = gzip
            result = dec.decompress(raw, max_length=CLUSTER_MAX_BODY_BYTES + 1)
            if len(result) > CLUSTER_MAX_BODY_BYTES or dec.unconsumed_tail:
                # max_length 截断：还有输入没喂进去，或输出已达 CAP+1 → 超限
                _send_json(handler, 413, {
                    'ok': False,
                    'error': f'decompressed body exceeds limit ({CLUSTER_MAX_BODY_MB}MB)',
                })
                return None
            if not dec.eof:
                # 合法但不完整（砍掉 trailer/末尾数据块）→ 声明 gzip 却流损坏
                _send_json(handler, 400, {
                    'ok': False,
                    'error': 'gzip decode failed: truncated gzip stream',
                })
                return None
            if dec.unused_data:
                # gzip member 正常结束后还挂了尾巴 → 不是压缩体超限
                _send_json(handler, 400, {
                    'ok': False,
                    'error': 'gzip decode failed: trailing garbage after gzip stream',
                })
                return None
            return result
        except zlib.error as e:
            _send_json(handler, 400, {
                'ok': False,
                'error': f'gzip decode failed: {e}',
            })
            return None
    else:
        # 允许非 gzip（调试方便）
        return raw


def _validate_domain(dom: Dict, idx: int) -> Optional[str]:
    """校验单域形状。返 None=通过，否则错误消息。"""
    prefix = dom.get('prefix')
    if prefix not in ('d', 's', 'c'):
        return f'domain[{idx}].prefix must be d|s|c, got {prefix!r}'

    ids = dom.get('ids')
    if not isinstance(ids, list):
        return f'domain[{idx}].ids must be list'

    # 空域不免校验：dim/vec/阈值/会话配对全部照常查（vec 长度期望恒为 0）。
    # 旧版在这里短路，:404/:408 硬索引缺字段 → KeyError 兜成 500。
    # ids 唯一性
    if len(set(ids)) != len(ids):
        return f'domain[{idx}].ids must be unique (duplicates found)'

    # ids 元素必须为 str
    for i, pid in enumerate(ids):
        if not isinstance(pid, str):
            return f'domain[{idx}].ids[{i}] must be str, got {type(pid).__name__}'

    dim = dom.get('dim')
    if not isinstance(dim, int) or dim <= 0:
        return f'domain[{idx}].dim must be positive int'
    # dim 白名单（计划 §2.1）
    if dim not in _VALID_DIMS:
        return f'domain[{idx}].dim must be in {_VALID_DIMS}, got {dim}'

    vec_b64 = dom.get('vec')
    if not isinstance(vec_b64, str):
        return f'domain[{idx}].vec must be base64 string'
    if len(ids) == 0 and vec_b64 != '':
        # 空域必须传空串：b64decode 默认会静默丢弃 '@@@@' 等非字母字符，
        # 只看解码后长度会放过形状错。
        return f'domain[{idx}].vec must be empty string for empty ids'

    try:
        vec_bytes = base64.b64decode(vec_b64)
    except Exception:
        return f'domain[{idx}].vec base64 decode failed'

    expected_bytes = len(ids) * dim * 4
    if len(vec_bytes) != expected_bytes:
        return (f'domain[{idx}].vec byte length {len(vec_bytes)} != '
                f'expected {expected_bytes} ({len(ids)} ids × {dim} dim × 4)')

    merge_cos = dom.get('mergeCos')
    if not isinstance(merge_cos, (int, float)) or not (0 < merge_cos <= 1):
        return f'domain[{idx}].mergeCos must be in (0, 1]'

    nn_cos_gate = dom.get('nnCosGate')
    if not isinstance(nn_cos_gate, (int, float)) or not (0 < nn_cos_gate <= 1):
        return f'domain[{idx}].nnCosGate must be in (0, 1]'

    nn_cos_min_size = dom.get('nnCosMinSize')
    if not isinstance(nn_cos_min_size, int) or nn_cos_min_size < 1:
        return f'domain[{idx}].nnCosMinSize must be positive int'

    # timesMs 校验（可选，必须与 ids 等长，元素为 int|null）
    times_ms = dom.get('timesMs')
    if times_ms is not None:
        if not isinstance(times_ms, list):
            return f'domain[{idx}].timesMs must be list'
        if len(times_ms) != len(ids):
            return f'domain[{idx}].timesMs length {len(times_ms)} != ids length {len(ids)}'
        for i, t in enumerate(times_ms):
            if t is not None and not isinstance(t, int):
                return f'domain[{idx}].timesMs[{i}] must be int|null, got {type(t).__name__}'

    # sessionIds 校验（可选，必须与 ids 等长，元素为 int|null）
    session_ids = dom.get('sessionIds')
    if session_ids is not None:
        if not isinstance(session_ids, list):
            return f'domain[{idx}].sessionIds must be list'
        if len(session_ids) != len(ids):
            return f'domain[{idx}].sessionIds length {len(session_ids)} != ids length {len(ids)}'
        for i, s in enumerate(session_ids):
            if s is not None and not isinstance(s, int):
                return f'domain[{idx}].sessionIds[{i}] must be int|null, got {type(s).__name__}'

    # sessionCos 校验（可选）
    session_cos = dom.get('sessionCos')
    if session_cos is not None:
        if not isinstance(session_cos, (int, float)) or not (0 < session_cos <= 1):
            return f'domain[{idx}].sessionCos must be in (0, 1]'

    # 会话字段强配对：任一侧（timesMs/sessionIds/sessionCos）单独出现都是
    # 契约错。旧版只拦 sessionIds 缺 sessionCos，放过 timesMs 缺 sessionCos
    # → build_session_ids 照跑但 session_cos=None → 静默换一套分区（成功返回
    # 错误答案）。显式 null 一律等同「缺」，不许静默分歧。
    has_session_source = times_ms is not None or session_ids is not None
    if has_session_source != (session_cos is not None):
        return (f'domain[{idx}] session fields must be paired: '
                f'timesMs|sessionIds <=> sessionCos')

    # sessionGapMin 校验（可选）；无会话源时给了也是契约错
    session_gap_min = dom.get('sessionGapMin')
    if session_gap_min is not None:
        if not isinstance(session_gap_min, int) or session_gap_min < 1:
            return f'domain[{idx}].sessionGapMin must be positive int'
        if not has_session_source:
            return (f'domain[{idx}].sessionGapMin requires '
                    f'timesMs|sessionIds + sessionCos')

    # mergeGuardDelta 校验（可选）
    merge_guard_delta = dom.get('mergeGuardDelta')
    if merge_guard_delta is not None:
        if not isinstance(merge_guard_delta, (int, float)):
            return f'domain[{idx}].mergeGuardDelta must be number'

    # timesMs 与 sessionIds 二选一互斥
    if times_ms is not None and session_ids is not None:
        return f'domain[{idx}] provides both timesMs and sessionIds (must provide one or neither)'

    return None


def _decode_vectors(dom: Dict) -> Dict[str, np.ndarray]:
    """解码 base64 向量为 dict[pid -> np.ndarray float32]。"""
    ids = dom['ids']
    dim = dom['dim']
    vec_bytes = base64.b64decode(dom['vec'])
    vecs_flat = np.frombuffer(vec_bytes, dtype=np.float32).reshape(len(ids), dim)
    return {pid: vecs_flat[i] for i, pid in enumerate(ids)}


def _decode_times_ms(dom: Dict) -> Optional[Dict[str, Optional[int]]]:
    """解码 timesMs（若提供）。"""
    times_ms_raw = dom.get('timesMs')
    if times_ms_raw is None:
        return None
    ids = dom['ids']
    return {ids[i]: t for i, t in enumerate(times_ms_raw)}


def _validate_pull_domain(dom: Dict, idx: int) -> Optional[str]:
    """server-pull 域形状校验：vec 不是必填；shas 必须与 ids 等长。"""
    if not isinstance(dom, dict):
        return f'domain[{idx}] must be object'
    if dom.get('prefix') not in ('d', 's', 'c'):
        return f'domain[{idx}].prefix must be d|s|c'
    ids, shas = dom.get('ids'), dom.get('shas')
    if not isinstance(ids, list) or not isinstance(shas, list):
        return f'domain[{idx}].ids/shas must be lists'
    if len(ids) != len(shas):
        return f'domain[{idx}].shas length != ids length'
    if any(not isinstance(x, str) for x in ids) or any(not isinstance(x, str) for x in shas):
        return f'domain[{idx}].ids/shas must be strings'
    dim = dom.get('dim')
    if dim not in _VALID_DIMS:
        return f'domain[{idx}].dim invalid'
    for key in ('mergeCos', 'nnCosGate'):
        v = dom.get(key)
        if not isinstance(v, (int, float)) or not (0 < v <= 1):
            return f'domain[{idx}].{key} must be in (0,1]'
    if not isinstance(dom.get('nnCosMinSize'), int) or dom['nnCosMinSize'] < 1:
        return f'domain[{idx}].nnCosMinSize must be positive int'
    sid = dom.get('sessionIds')
    if sid is not None and (not isinstance(sid, list) or len(sid) != len(ids)):
        return f'domain[{idx}].sessionIds length mismatch'
    if sid is not None and dom.get('sessionCos') is None:
        return f'domain[{idx}] session fields must be paired'
    if dom.get('sessionCos') is not None and sid is None:
        return f'domain[{idx}] session fields must be paired'
    return None


class ClusterHandler(BaseHTTPRequestHandler):
    """HTTP 请求处理器。"""
    protocol_version = 'HTTP/1.1'
    # 照抄现役 fc_enrich/app.py:457-460：协议 1.1 + socket 超时。
    timeout = 60  # 防止客户端谎报 Content-Length 挂住工作线程

    def log_message(self, format, *args):
        """抑制默认日志（FC 控制台有自己的日志）。"""
        pass

    def do_GET(self):
        if self.path == '/healthz':
            self._handle_healthz()
        else:
            _send_json(self, 404, {
                'ok': False,
                'error': f'unknown path {self.path!r}',
            })

    def do_POST(self):
        # keep-alive 守卫（fc_enrich/app.py:501-537）：任何提前返回都不读
        # body（含未知路径 404），残留字节会被同连接下一请求的解析器当
        # 请求行吞掉——先按关连接处理。
        self.close_connection = True
        if self.path == '/cluster':
            self._handle_cluster_pull_aware()
        elif self.path == '/neardup':
            self._handle_neardup()
        else:
            _send_json(self, 404, {
                'ok': False,
                'error': f'unknown path {self.path!r}',
            })

    def _handle_healthz(self):
        """GET /healthz：返回 numpy 版本 + 算法指纹。不受鉴权。"""
        _send_json(self, 200, {
            'ok': True,
            'numpy': np.__version__,
            'algo_sha8': _ALGO_SHA8,
            'pull': 'v1',
            'cache_pull': cache_pull.fingerprint(),
        })

    def _handle_cluster_pull_aware(self):
        """同一 /cluster 路径按顶层 pull 指纹分流；body 只读一次。"""
        self.close_connection = True
        if not _auth_gate(self):
            return
        body = _decode_body(self)
        if body is None:
            return
        try:
            payload = json.loads(body)
        except Exception as e:
            _send_json(self, 400, {'ok': False, 'error': f'JSON parse failed: {e}'})
            return
        if not isinstance(payload, dict):
            _send_json(self, 400, {'ok': False, 'error': 'payload must be object'})
            return
        if payload.get('pull') == 'v1':
            # 已解析+读完 body：直接跑 pull 内逻辑，避免二次 _decode_body。
            self._handle_pull_parsed(payload)
        else:
            self._handle_cluster_parsed(payload)

    def _handle_pull_parsed(self, payload):
        """server-pull：ids+sha → enrich 缓存重建向量 → 现役 compute_domain_emit。

        死线在拉取循环**之前**计算；32 线程并行 OSS GET（每次调用重签），
        提交前/等待中 ≤1s 查死线，越线走既有 503 语义。
        """
        t0 = time.monotonic()
        deadline = t0 + float(CLUSTER_BUDGET_S)
        domains = payload.get('domains')
        if not isinstance(domains, list) or not domains:
            _send_json(self, 400, {'ok': False, 'error': 'domains must be non-empty'})
            return
        for i, dom in enumerate(domains):
            err = _validate_pull_domain(dom, i)
            if err:
                _send_json(self, 400, {'ok': False, 'error': err})
                return

        decoded = []
        try:
            for dom in domains:
                ids, shas = dom['ids'], dom['shas']
                inline = dom.get('inline') or {}
                vecs, missing = {}, []
                pending = []  # (pid, sha)
                for pid, sha in zip(ids, shas):
                    item = inline.get(pid) if isinstance(inline, dict) else None
                    if isinstance(item, dict) and isinstance(item.get('vec'), str):
                        try:
                            raw = base64.b64decode(item['vec'])
                            if len(raw) != dom['dim'] * 4:
                                raise ValueError('inline dim mismatch')
                            vecs[pid] = np.frombuffer(raw, dtype=np.float32)
                            continue
                        except Exception:
                            _send_json(self, 400, {'ok': False,
                                                   'error': f'inline vector invalid: {pid}'})
                            return
                    pending.append((pid, sha))

                def fetch(item):
                    pid, sha = item
                    _check_deadline_pull(deadline)
                    return pid, cache_pull.lookup(
                        sha, cache_pull.OCR_VEC_DIM, cache_pull.VIS_VEC_DIM,
                        cache_pull.PULL_LANES, deadline=deadline)

                # 32 车道契约为连接池并发上限（不是 32 个长驻连接）；线程池按
                # 任务块提交，每块前查死线，等待最多 1s 再查。
                pool = ThreadPoolExecutor(max_workers=32)
                try:
                    BATCH = 256
                    for off in range(0, len(pending), BATCH):
                        _check_deadline_pull(deadline)
                        futures = [pool.submit(fetch, it)
                                   for it in pending[off:off + BATCH]]
                        while futures:
                            done, futures = wait(
                                futures, timeout=1,
                                return_when=FIRST_EXCEPTION)
                            _check_deadline_pull(deadline)
                            for fut in done:
                                pid, cached = fut.result()
                                key = 'ocr_vec' if dom['prefix'] == 'd' else 'visual_vec'
                                vec = cached.get(key) if cached is not None else None
                                if vec is None or len(vec) != dom['dim']:
                                    missing.append(pid)
                                    vecs[pid] = np.zeros(dom['dim'], dtype=np.float32)
                                else:
                                    vecs[pid] = np.asarray(vec, dtype=np.float32)
                finally:
                    # 死线时不能等队列里剩余 GET（否则 503 迟到）：弃未开始任务，
                    # 已开始的线程池内部线程会随进程/请求结束自然回收。
                    pool.shutdown(wait=False, cancel_futures=True)
                if missing:
                    _send_json(self, 400, {
                        'ok': False,
                        'error': f'pull cache miss: {len(missing)} ids',
                        'missing': missing[:5000],
                        'prefix': dom['prefix'],
                    })
                    return
                decoded.append({
                    'prefix': dom['prefix'], 'ids': ids, 'vecs': vecs,
                    'mergeCos': dom['mergeCos'], 'nnCosGate': dom['nnCosGate'],
                    'nnCosMinSize': dom['nnCosMinSize'],
                    'sessionIds': dom.get('sessionIds'),
                    'sessionCos': dom.get('sessionCos'),
                    'sessionGapMin': _session_gap_min(dom),
                    'mergeGuardDelta': dom.get('mergeGuardDelta'),
                })
        except cluster_core.BudgetExceeded:
            return self._send_budget_exceeded(t0, [])

        result_domains = []
        for dom in decoded:
            try:
                emit = cluster_core.compute_domain_emit(
                    prefix=dom['prefix'], ids=dom['ids'], vecs=dom['vecs'],
                    merge_cos=dom['mergeCos'], nn_cos_gate=dom['nnCosGate'],
                    nn_cos_min_size=dom['nnCosMinSize'],
                    session_ids=dom['sessionIds'], session_cos=dom['sessionCos'],
                    merge_guard_delta=dom['mergeGuardDelta'], deadline=deadline,
                )
            except cluster_core.BudgetExceeded:
                return self._send_budget_exceeded(t0, result_domains)
            result_domains.append({
                'prefix': dom['prefix'], 'clusters': emit['clusters'],
                'nClusters': emit['nClusters'], 'nSingles': emit['nSingles'],
            })
        resp_gzip = gzip.compress(json.dumps({
            'ok': True, 'domains': result_domains,
            'elapsedMs': int((time.monotonic() - t0) * 1000),
        }).encode())
        self.send_response(200)
        if self.close_connection:
            self.send_header('Connection', 'close')
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Encoding', 'gzip')
        self.send_header('Content-Length', str(len(resp_gzip)))
        self.end_headers()
        self.wfile.write(resp_gzip)

    def _handle_cluster_parsed(self, payload):
        """现役 /cluster 的已解析版本（body 由 pull-aware 分发器读取）。"""
        t0 = time.monotonic()
        domains = payload.get('domains')
        if not isinstance(domains, list) or not domains:
            _send_json(self, 400, {'ok': False, 'error': 'domains must be non-empty'})
            return
        for i, dom in enumerate(domains):
            err = _validate_domain(dom, i)
            if err:
                _send_json(self, 400, {'ok': False, 'error': err})
                return
        decoded_domains = []
        for dom in domains:
            if not dom['ids']:
                decoded_domains.append({
                    'prefix': dom['prefix'], 'ids': [], 'vecs': {},
                    'mergeCos': dom['mergeCos'], 'nnCosGate': dom['nnCosGate'],
                    'nnCosMinSize': dom['nnCosMinSize'], 'sessionIds': None,
                    'sessionCos': None, 'sessionGapMin': None,
                    'mergeGuardDelta': None,
                })
                continue
            decoded_domains.append({
                'prefix': dom['prefix'], 'ids': dom['ids'],
                'vecs': _decode_vectors(dom),
                'mergeCos': dom['mergeCos'], 'nnCosGate': dom['nnCosGate'],
                'nnCosMinSize': dom['nnCosMinSize'],
                'sessionIds': dom.get('sessionIds'),
                'timesMs': _decode_times_ms(dom),
                'sessionCos': dom.get('sessionCos'),
                'sessionGapMin': _session_gap_min(dom),
                'mergeGuardDelta': dom.get('mergeGuardDelta'),
            })
        result_domains = []
        deadline = t0 + float(CLUSTER_BUDGET_S)
        for dom in decoded_domains:
            if time.monotonic() >= deadline:
                return self._send_budget_exceeded(t0, result_domains)
            session_ids = dom.get('sessionIds')
            if session_ids is None and dom.get('timesMs') is not None:
                session_ids = cluster_core.build_session_ids(
                    dom['ids'], dom['timesMs'], dom['sessionGapMin'])
            try:
                emit = cluster_core.compute_domain_emit(
                    prefix=dom['prefix'], ids=dom['ids'], vecs=dom['vecs'],
                    merge_cos=dom['mergeCos'], nn_cos_gate=dom['nnCosGate'],
                    nn_cos_min_size=dom['nnCosMinSize'],
                    session_ids=session_ids, session_cos=dom['sessionCos'],
                    merge_guard_delta=dom['mergeGuardDelta'], deadline=deadline,
                )
            except cluster_core.BudgetExceeded:
                return self._send_budget_exceeded(t0, result_domains)
            result_domains.append({
                'prefix': dom['prefix'], 'clusters': emit['clusters'],
                'nClusters': emit['nClusters'], 'nSingles': emit['nSingles'],
            })
        resp_gzip = gzip.compress(json.dumps({
            'ok': True, 'domains': result_domains,
            'elapsedMs': int((time.monotonic() - t0) * 1000),
        }).encode())
        self.send_response(200)
        if self.close_connection:
            self.send_header('Connection', 'close')
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Encoding', 'gzip')
        self.send_header('Content-Length', str(len(resp_gzip)))
        self.end_headers()
        self.wfile.write(resp_gzip)

    def _send_budget_exceeded(self, t0, result_domains):
        elapsed = time.monotonic() - t0
        _send_json(self, 503, {
            'ok': False,
            'error': f'budget exceeded ({elapsed:.1f}s > {CLUSTER_BUDGET_S}s)',
            'partial': True,
            'domains': result_domains,
        })

    def _handle_neardup(self):
        """POST /neardup：ids+sha → cos 近重复 pairs；只回 pairs，不写库。"""
        try:
            self._handle_neardup_inner()
        except Exception as e:
            _send_json(self, 500, {'ok': False, 'error': f'internal error: {e}'})

    def _handle_neardup_inner(self):
        t0 = time.monotonic()
        self.close_connection = True
        if not _auth_gate(self):
            return
        body = _decode_body(self)
        if body is None:
            return
        try:
            payload = json.loads(body)
        except Exception as e:
            _send_json(self, 400, {'ok': False, 'error': f'JSON parse failed: {e}'})
            return
        ids = payload.get('ids')
        shas = payload.get('shas')
        cos_min = payload.get('cosMin')
        if (not isinstance(ids, list) or not isinstance(shas, list)
                or len(ids) != len(shas)
                or not all(isinstance(x, str) for x in ids)
                or not all(isinstance(x, str) for x in shas)
                or not isinstance(cos_min, (int, float))
                or not (0 < cos_min <= 1)):
            _send_json(self, 400, {'ok': False,
                                   'error': 'invalid neardup request (ids+shas+cosMin)'})
            return
        if not ids:
            _send_json(self, 200, {'ok': True, 'pairs': []})
            return

        # 从 enrich 缓存取视觉向量；deadline 在拉取循环前起算。
        deadline = t0 + float(CLUSTER_BUDGET_S)
        inline = payload.get('inline') or {}
        if not isinstance(inline, dict):
            _send_json(self, 400, {'ok': False, 'error': 'inline must be object'})
            return
        vectors, missing, pending = [None] * len(ids), [], []
        for idx, (pid, sha) in enumerate(zip(ids, shas)):
            item = inline.get(pid)
            if isinstance(item, dict) and isinstance(item.get('vec'), str):
                try:
                    raw = base64.b64decode(item['vec'])
                    if len(raw) != cache_pull.VIS_VEC_DIM * 4:
                        raise ValueError('inline dim mismatch')
                    vectors[idx] = np.frombuffer(raw, dtype=np.float32)
                    continue
                except Exception:
                    _send_json(self, 400, {'ok': False,
                                           'error': f'inline vector invalid: {pid}'})
                    return
            pending.append((idx, pid, sha))

        def fetch(item):
            idx, pid, sha = item
            _check_deadline_pull(deadline)
            return idx, pid, cache_pull.vectors_for_sha(sha, deadline=deadline)

        try:
            pool = ThreadPoolExecutor(max_workers=32)
            try:
                BATCH = 256
                for off in range(0, len(pending), BATCH):
                    _check_deadline_pull(deadline)
                    futures = [pool.submit(fetch, it) for it in pending[off:off + BATCH]]
                    while futures:
                        done, futures = wait(futures, timeout=1,
                                             return_when=FIRST_EXCEPTION)
                        _check_deadline_pull(deadline)
                        for fut in done:
                            idx, pid, (_, vis) = fut.result()
                            if vis is None or len(vis) != cache_pull.VIS_VEC_DIM:
                                missing.append(pid)
                                vectors[idx] = np.zeros(cache_pull.VIS_VEC_DIM,
                                                        dtype=np.float32)
                            else:
                                vectors[idx] = np.asarray(vis, dtype=np.float32)
            finally:
                pool.shutdown(wait=False, cancel_futures=True)
        except cluster_core.BudgetExceeded:
            _send_json(self, 503, {'ok': False, 'error': 'neardup budget exceeded'})
            return

        if missing:
            _send_json(self, 400, {
                'ok': False,
                'error': f'pull cache miss: {len(missing)} ids',
                'missing': missing[:5000],
            })
            return

        try:
            pairs = cluster_core.near_dup_pairs(ids, vectors, cos_min, deadline=deadline)
        except cluster_core.BudgetExceeded:
            _send_json(self, 503, {'ok': False, 'error': 'neardup budget exceeded'})
            return
        _send_json(self, 200, {'ok': True, 'pairs': [[a, b] for a, b in pairs]})

def main():
    """启动 HTTP 服务。"""
    print(f'[fc_cluster] starting on port {PORT}')
    print(f'[fc_cluster] ENRICH_TOKEN: {"set" if ENRICH_TOKEN else "NOT SET (fail-closed)"}')
    print(f'[fc_cluster] CLUSTER_MAX_BODY_MB={CLUSTER_MAX_BODY_MB}')
    print(f'[fc_cluster] CLUSTER_BUDGET_S={CLUSTER_BUDGET_S}')
    print(f'[fc_cluster] CLUSTER_THREADS={_CLUSTER_THREADS}')
    print(f'[fc_cluster] algo_sha8={_ALGO_SHA8}')
    print(f'[fc_cluster] numpy={np.__version__}')

    server = ThreadingHTTPServer(('0.0.0.0', PORT), ClusterHandler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\n[fc_cluster] shutting down')
        server.shutdown()


if __name__ == '__main__':
    main()
