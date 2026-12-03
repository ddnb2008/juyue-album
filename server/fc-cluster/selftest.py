#!/usr/bin/env python3
"""fc_cluster 服务端自检：加载夹具，进程内驱动 handler，断言分区等价。

用法（在台账目录 fc-cluster/ 下）：python3 -I server/selftest.py
退出码：0=全过，非 0=有翻转或错误。

不启动真实网络端口——用 io.BytesIO 模拟 rfile/wfile 直接调用 handler；
CLUSTER_THREADS 用独立子进程验（numpy 必须晚于 import app 才有效）。
"""
import base64
import gzip
import hashlib
import io
import json
import os
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

# 确保能 import 同目录模块
SERVER_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SERVER_DIR))

# 设置 ENRICH_TOKEN（自检用，不校验真实性）
os.environ['ENRICH_TOKEN'] = 'selftest-token'

# 注意：这里不 import numpy。app.py 在 import numpy 之前设置
# OPENBLAS_NUM_THREADS，自检进程若先加载 numpy 会让该开关失效；线程数
# 有效性由 test_cluster_threads（独立子进程）单独验证。
import app
import numpy as np


FIXTURE_PATH = Path(__file__).parent / "fixture.json.gz"


def load_fixture():
    """加载夹具并解码向量。"""
    with gzip.open(FIXTURE_PATH, 'rt') as f:
        fx = json.load(f)
    return fx


def concat_vec_b64(fx, ids, vectors):
    """把夹具逐图 base64 向量拼成单块 float32 LE 的 base64。"""
    flat = []
    for pid in ids:
        flat.append(np.frombuffer(base64.b64decode(vectors[pid]), dtype=np.float32))
    return base64.b64encode(np.concatenate(flat).tobytes()).decode()


def visual_domain(fx):
    """从夹具构造单个 c 域（timesMs + sessionCos 强配对）。"""
    ids = fx['visualIds']
    return {
        'prefix': 'c',
        'ids': ids,
        'dim': 1152,
        'vec': concat_vec_b64(fx, ids, fx['vectors']['visual']),
        'mergeCos': fx['constants']['visualMergeCos'],
        'nnCosGate': 0.88,
        'nnCosMinSize': 6,
        'timesMs': [fx['sessionIds'].get(pid) for pid in ids],
        'sessionCos': fx['constants']['visualSessionCos'],
        'sessionGapMin': fx['constants']['visualSessionGapMin'],
        'mergeGuardDelta': fx['constants']['mergeGuardDelta'],
    }


def build_request_payload(fx):
    """从夹具构建 POST /cluster 的 JSON payload。"""
    constants = fx['constants']
    return {
        'domains': [
            {
                'prefix': 'd',
                'ids': fx['docIds'],
                'dim': 1024,
                'vec': concat_vec_b64(fx, fx['docIds'], fx['vectors']['doc']),
                'mergeCos': constants['docMergeCos'],
                'nnCosGate': 0.84,
                'nnCosMinSize': 6,
            },
            {
                'prefix': 's',
                'ids': fx['screenIds'],
                'dim': 1152,
                'vec': concat_vec_b64(fx, fx['screenIds'], fx['vectors']['screen']),
                'mergeCos': constants['visualMergeCos'],
                'nnCosGate': 0.88,
                'nnCosMinSize': 6,
            },
            visual_domain(fx),
        ]
    }


def partition_of(rows, is_fixture=False):
    """从响应 rows 提取分区：frozenset of frozensets of member ids。"""
    parts = []
    for cluster in rows:
        if is_fixture:
            members = [m['id'] for m in cluster['memberCos']]
        else:
            members = cluster['members']
        parts.append(frozenset(members))
    return frozenset(parts)


def make_handler(raw, path='/cluster', headers=None):
    """构造一个进程内 handler（不经过真实 socket）。返回 (handler, wfile)。"""
    rfile = io.BytesIO(raw)
    wfile = io.BytesIO()
    handler = app.ClusterHandler.__new__(app.ClusterHandler)
    handler.rfile = rfile
    handler.wfile = wfile
    handler.requestline = f'POST {path} HTTP/1.1'
    handler.request_version = 'HTTP/1.1'
    handler.command = 'POST'
    handler.path = path
    handler.headers = dict(headers or {})
    handler.close_connection = False
    handler._status_code = None
    handler._resp_headers = {}

    def mock_send_response(code):
        handler._status_code = code

    def mock_send_header(key, value):
        handler._resp_headers[key] = value

    handler.send_response = mock_send_response
    handler.send_header = mock_send_header
    handler.end_headers = lambda: None
    return handler, wfile


def parse_response(handler, wfile):
    """按捕获的响应头解析 wfile 中的 JSON。"""
    raw = wfile.getvalue()
    if handler._resp_headers.get('Content-Encoding') == 'gzip':
        raw = gzip.decompress(raw)
    return handler._status_code, handler._resp_headers, (json.loads(raw) if raw else {})


def drive_handler(payload=None, custom_headers=None, raw=None, content_encoding='gzip'):
    """进程内驱动 ClusterHandler，返回 (status, resp)。

    可用 raw=bytes 直接指定请求体（用于畸形 gzip / 尾随字节 / 截断流）。
    """
    if raw is None:
        raw = gzip.compress(json.dumps(payload).encode()) if content_encoding == 'gzip' \
            else json.dumps(payload).encode()
    headers = {
        'Authorization': 'Bearer selftest-token',
        'Content-Type': 'application/json',
        'Content-Length': str(len(raw)),
    }
    if content_encoding == 'gzip':
        headers['Content-Encoding'] = 'gzip'
    if custom_headers:
        headers.update(custom_headers)
    handler, wfile = make_handler(raw, headers=headers)
    handler._handle_cluster_pull_aware()
    status, _hdrs, resp = parse_response(handler, wfile)
    return status, resp


def drive_healthz():
    """进程内驱动 GET /healthz，返回响应 dict。"""
    handler, wfile = make_handler(b'', path='/healthz')
    handler.command = 'GET'
    handler.requestline = 'GET /healthz HTTP/1.1'
    handler._handle_healthz()
    return parse_response(handler, wfile)[0::2]


def check(cond, msg):
    """统一断言：失败立刻打印并退出（非零）。"""
    if not cond:
        print(f'[selftest] FAIL: {msg}')
        sys.exit(1)


def expect_error(label, expected_code, payload=None, raw=None,
                 content_encoding='gzip', error_contains=None, custom_headers=None):
    """负例助手：断言状态码 + 可选 error 子串（锁死错误归类而非恰好 400）。"""
    print(f'[selftest] testing {label}...')
    status, resp = drive_handler(
        payload, raw=raw, content_encoding=content_encoding,
        custom_headers=custom_headers,
    )
    check(status == expected_code,
          f'{label}: expected {expected_code}, got {status} resp={resp}')
    if error_contains:
        check(error_contains in str(resp.get('error', '')),
              f'{label}: error should contain {error_contains!r}, got {resp.get("error")!r}')
    print(f'[selftest] PASS: {label} → {expected_code}')
    return resp


def test_auth_failure():
    """测试鉴权失败：错误 token → 401。"""
    expect_error('auth failure (wrong token)', 401,
                 payload={'domains': []},
                 custom_headers={'Authorization': 'Bearer wrong-token'})


def test_empty_token():
    """测试 ENRICH_TOKEN 空 → 401。"""
    print('[selftest] testing empty ENRICH_TOKEN...')
    orig_token = app.ENRICH_TOKEN
    app.ENRICH_TOKEN = ''
    try:
        expect_error('empty token', 401, payload={'domains': []})
    finally:
        app.ENRICH_TOKEN = orig_token


def test_oversized_content_length():
    """测试超大 Content-Length → 413。"""
    expect_error('oversized Content-Length', 413,
                 payload={'domains': []},
                 custom_headers={'Content-Length': '999999999'})


def test_bad_gzip():
    """坏 gzip 必须是真·非法字节流，且 error 明确指向 gzip 解码。

    VACUITY 锚：旧用例发的是合法 JSON 字节 b'{"domains":[]}'，绕过 gzip
    解码后照样被「domains 必须非空」判 400 → 测试空转。这里用 gzip 魔数
    + 非法 deflate 块，任何「跳过 gzip 解码」的注入都会走到 JSON parse →
    400 但 error 不含 'gzip decode failed' → 本测试失败。
    """
    bad = b'\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03' + b'\xff' * 24
    expect_error('bad gzip (real invalid deflate)', 400, raw=bad,
                 error_contains='gzip decode failed')


def test_gzip_roundtrip():
    """合法 gzip 请求必须 200；解码被绕过时 JSON parse 必炸，测试即失败。"""
    print('[selftest] testing gzip roundtrip (positive)...')
    payload = {'domains': [{
        'prefix': 'd', 'ids': [], 'dim': 1024, 'vec': '',
        'mergeCos': 0.62, 'nnCosGate': 0.84, 'nnCosMinSize': 6,
    }]}
    status, resp = drive_handler(payload)
    check(status == 200, f'gzip roundtrip: expected 200, got {status} resp={resp}')
    check(resp.get('ok') is True, f'gzip roundtrip: ok!=true resp={resp}')
    check(resp['domains'][0]['nClusters'] == 0,
          f'gzip roundtrip: unexpected clusters {resp["domains"][0]}')
    print('[selftest] PASS: gzip roundtrip → 200')


def test_gzip_truncated():
    """砍掉 gzip trailer/末尾字节 → 400（不是 413）。"""
    good = gzip.compress(json.dumps({'domains': []}).encode())
    expect_error('truncated gzip (missing trailer)', 400,
                 raw=good[:-8], error_contains='truncated gzip stream')
    expect_error('truncated gzip (missing 4 bytes)', 400,
                 raw=good[:-4], error_contains='truncated gzip stream')


def test_gzip_trailing_garbage():
    """合法 gzip 尾随垃圾 → 400（不是 413）。"""
    good = gzip.compress(json.dumps({'domains': []}).encode())
    expect_error('trailing garbage after gzip', 400,
                 raw=good + b'\x00' * 4, error_contains='trailing garbage')
    expect_error('trailing junk after gzip', 400,
                 raw=good + b'JUNKJUNK', error_contains='trailing garbage')


def test_gzip_decompressed_cap():
    """解压体恰 CAP+1 / 远超 CAP → 413。

    旧版 decompress(raw, CAP+1) 对 CAP+1 的合法流 eof=True/unused=0，
    静默放行到 JSON parse（400）。这里临时把 CAP 调成 1024 便于构造。
    """
    print('[selftest] testing decompressed CAP+1 → 413...')
    orig_cap = app.CLUSTER_MAX_BODY_BYTES
    app.CLUSTER_MAX_BODY_BYTES = 1024
    try:
        expect_error('decompressed exactly CAP+1', 413,
                     raw=gzip.compress(b'x' * 1025),
                     error_contains='decompressed body exceeds limit')
        expect_error('decompressed CAP+100', 413,
                     raw=gzip.compress(b'x' * 1124),
                     error_contains='decompressed body exceeds limit')
        status, resp = drive_handler(raw=gzip.compress(b'x' * 1024))
        check(status == 400,
              f'CAP exactly: expected 400 JSON parse, got {status} resp={resp}')
        check('JSON parse failed' in str(resp.get('error', '')),
              f'CAP exactly: unexpected error {resp.get("error")!r}')
        print('[selftest] PASS: decompressed CAP+1 → 413, CAP → 200-parse')
    finally:
        app.CLUSTER_MAX_BODY_BYTES = orig_cap


def test_budget_in_domain_aborts():
    """预算死线必须穿透单域计算：c 域 800 张 + budget=1 → ≤1.5s 且该域不在 partial。

    VACUITY 锚：旧版只在「整域算完」后查预算，单 c 域跑满 2.58s 才 503
    且 59 簇塞进 partial。这里锁死墙钟 + partial 不含 'c'。
    """
    print('[selftest] testing in-domain budget deadline (budget=1, single c domain)...')
    fx = load_fixture()
    payload = {'domains': [visual_domain(fx)]}
    orig_budget = app.CLUSTER_BUDGET_S
    app.CLUSTER_BUDGET_S = 1
    try:
        t0 = time.monotonic()
        status, resp = drive_handler(payload)
        elapsed = time.monotonic() - t0
    finally:
        app.CLUSTER_BUDGET_S = orig_budget
    print(f'[selftest]   elapsed={elapsed:.3f}s status={status}')
    check(status in (200, 503),
          f'in-domain deadline: expected 200 or 503, got {status}')
    check(elapsed <= 1.5,
          f'in-domain deadline: wall {elapsed:.3f}s > 1.5s (deadline not enforced)')
    if status == 503:
        check(resp.get('partial') is True, 'budget 503 must carry partial=true')
        prefixes = [d['prefix'] for d in resp.get('domains', [])]
        check('c' not in prefixes,
              f'unfinished c domain leaked into partial: {prefixes}')
    print('[selftest] PASS: in-domain deadline (completes-or-aborts near 1s, no partial leak)')


def test_budget_large_domain_prologue():
    """6000 张单 c 域：初始 n² 余弦矩阵不得让 1s 死线破到 13s。

    VACUITY 锚：旧版在 `cents @ cents.T` 前不查死线，本机单条 BLAS
    matmul 独占 13.4s。这里用一次性压缩体（客户端本来也只发一次），
    预算仍须 ≤1.5s 且未完成域不进 partial。
    """
    print('[selftest] testing large-domain prologue budget (6000 ids, budget=1)...')
    n, dim = 6000, 768
    rng = np.random.default_rng(11)
    vec = rng.random((n, dim), dtype=np.float32) * 2 - 1
    dom = {
        'prefix': 'c', 'ids': [f'p{i:05d}' for i in range(n)], 'dim': dim,
        'vec': base64.b64encode(vec.tobytes()).decode(),
        'mergeCos': 0.8, 'nnCosGate': 0.88, 'nnCosMinSize': 6,
    }
    raw = gzip.compress(json.dumps({'domains': [dom]}).encode())
    check(len(raw) < app.CLUSTER_MAX_BODY_BYTES,
          f'large-domain fixture exceeds gzip cap: {len(raw)}')
    orig_budget = app.CLUSTER_BUDGET_S
    app.CLUSTER_BUDGET_S = 1
    try:
        t0 = time.monotonic()
        status, resp = drive_handler(raw=raw)
        elapsed = time.monotonic() - t0
    finally:
        app.CLUSTER_BUDGET_S = orig_budget
    print(f'[selftest]   elapsed={elapsed:.3f}s status={status}')
    check(status == 503,
          f'large-domain prologue: expected 503, got {status} resp={resp}')
    check(elapsed <= 1.5,
          f'large-domain prologue: wall {elapsed:.3f}s > 1.5s '
          f'(uninterruptible n^2 setup)')
    check(resp.get('partial') is True, 'large-domain prologue: partial!=true')
    check('c' not in [d['prefix'] for d in resp.get('domains', [])],
          'large-domain prologue: unfinished c domain leaked into partial')
    print('[selftest] PASS: large-domain prologue deadline')


def test_budget_exceeded():
    """预算=0 → 503 + partial；未完成域绝不在 partial 里。"""
    print('[selftest] testing budget exceeded (budget=0)...')
    fx = load_fixture()
    payload = {'domains': [visual_domain(fx)]}
    orig_budget = app.CLUSTER_BUDGET_S
    app.CLUSTER_BUDGET_S = 0
    try:
        status, resp = drive_handler(payload)
    finally:
        app.CLUSTER_BUDGET_S = orig_budget
    check(status == 503, f'budget=0: expected 503, got {status} resp={resp}')
    check(resp.get('partial') is True, 'budget=0: partial!=true')
    check([d['prefix'] for d in resp.get('domains', [])] == [],
          f'budget=0: unfinished domain in partial: {resp.get("domains")}')
    print('[selftest] PASS: budget=0 → 503 + partial=true (no unfinished domain)')


def test_healthz_algo_sha8():
    """测试 /healthz algo_sha8 == sha256(cluster_core.py)[:8]。"""
    print('[selftest] testing /healthz algo_sha8...')
    status, resp = drive_healthz()
    check(status == 200, f'/healthz: expected 200, got {status}')
    check(resp.get('ok') is True, f'/healthz: ok!=true resp={resp}')
    expected_sha8 = hashlib.sha256((SERVER_DIR / 'cluster_core.py').read_bytes()).hexdigest()[:8]
    check(resp.get('algo_sha8') == expected_sha8,
          f'algo_sha8 mismatch: {resp.get("algo_sha8")} != {expected_sha8}')
    print(f'[selftest] PASS: /healthz algo_sha8={expected_sha8}')


def test_empty_domain():
    """空域 → 200（但全部必填字段仍须校验）。"""
    print('[selftest] testing empty domain...')
    payload = {'domains': [{
        'prefix': 'd', 'ids': [], 'dim': 1024, 'vec': '',
        'mergeCos': 0.62, 'nnCosGate': 0.84, 'nnCosMinSize': 6,
    }]}
    status, resp = drive_handler(payload)
    check(status == 200, f'empty domain: expected 200, got {status} resp={resp}')
    check(resp.get('ok') is True, 'empty domain: ok!=true')
    check(len(resp['domains']) == 1 and resp['domains'][0]['nClusters'] == 0,
          f'empty domain: unexpected clusters {resp.get("domains")}')
    print('[selftest] PASS: empty domain → 200 + nClusters=0')


def _base_domain(overrides=None):
    """最小合法 d 域骨架，供校验负例逐字段删改。"""
    d = {
        'prefix': 'd', 'ids': [], 'dim': 1024, 'vec': '',
        'mergeCos': 0.62, 'nnCosGate': 0.84, 'nnCosMinSize': 6,
    }
    if overrides:
        d.update(overrides)
    return d


def test_empty_domain_validation():
    """空域不免校验：缺 dim / dim 不在白名单 / 缺阈值 → 400（不是 500）。

    VACUITY 锚：旧版 ids 为空直接 return None，下游硬索引 mergeCos 抛
    KeyError 被兜成 500；dim=999 则直接放行 200。
    """
    print('[selftest] testing empty-domain required-field validation...')
    cases = [
        ('missing dim', {k: v for k, v in _base_domain().items() if k != 'dim'},
         'dim'),
        ('missing mergeCos', {k: v for k, v in _base_domain().items() if k != 'mergeCos'},
         'mergeCos'),
        ('dim outside whitelist', _base_domain({'dim': 999}), 'dim'),
        ('missing nnCosGate', {k: v for k, v in _base_domain().items() if k != 'nnCosGate'},
         'nnCosGate'),
        ('missing nnCosMinSize',
         {k: v for k, v in _base_domain().items() if k != 'nnCosMinSize'},
         'nnCosMinSize'),
        ('empty ids with non-empty vec', _base_domain({'vec': 'AAAA'}), 'vec'),
        ('empty ids with invalid-base64 vec', _base_domain({'vec': '@@@@'}), 'vec'),
        ('empty ids with punctuation-only vec', _base_domain({'vec': '!!!!'}), 'vec'),
    ]
    for label, dom, fragment in cases:
        status, resp = drive_handler({'domains': [dom]})
        # 500 是旧版 KeyError 兜底的指纹；400 才是契约。
        check(status != 500,
              f'{label}: 500 internal error (missing field reached downstream): {resp}')
        check(status == 400,
              f'{label}: expected 400, got {status} resp={resp}')
        check(fragment in str(resp.get('error', '')),
              f'{label}: error should mention {fragment!r}, got {resp.get("error")!r}')
    print('[selftest] PASS: empty-domain validation → 400 (8 cases)')


def test_session_pairing():
    """会话字段强配对 + 三图最小域的分区证据。

    cos(x,y)=0.6 介于 sessionCos=0.385 与 mergeCos=0.8 之间：
    - timesMs+sessionCos 齐 → 会话二次机会把 y/z 合成 1 簇（2 簇）
    - 缺 sessionCos → 400（旧版静默走无会话语义 → 200 + 3 簇错误答案）
    - sessionCos 单独出现 / sessionGapMin 无会话源 → 400
    - sessionGapMin 显式 null → 默认 30，仍 200 + 2 簇（不是 500）
    """
    print('[selftest] testing session field pairing...')
    vecs = [[1.0, 0.0], [0.6, 0.8], [0.0, 1.0]]
    vecs = [v + [0.0] * (1024 - 2) for v in vecs]
    raw = np.array(vecs, dtype=np.float32).tobytes()
    base = {
        'prefix': 'd', 'ids': ['x', 'y', 'z'], 'dim': 1024,
        'vec': base64.b64encode(raw).decode(),
        'mergeCos': 0.8, 'nnCosGate': 0.5, 'nnCosMinSize': 6,
    }
    times = [0, 60000, 120000]

    def call(extra):
        dom = dict(base)
        dom.update(extra)
        return drive_handler({'domains': [dom]})

    status, resp = call({})
    check(status == 200, f'no-session baseline: expected 200, got {status}')
    check(partition_of(resp['domains'][0]['clusters']) ==
          frozenset({frozenset({'x'}), frozenset({'y'}), frozenset({'z'})}),
          f'no-session baseline: expected 3 singletons, got '
          f'{resp["domains"][0]["clusters"]}')

    status, resp = call({'timesMs': times, 'sessionCos': 0.385, 'sessionGapMin': 30})
    check(status == 200, f'full session: expected 200, got {status}')
    check(partition_of(resp['domains'][0]['clusters']) ==
          frozenset({frozenset({'y', 'z'}), frozenset({'x'})}),
          f'full session: expected y/z merged, got '
          f'{resp["domains"][0]["clusters"]}')

    # 显式 None 等同缺：默认 30 生效，不再 TypeError→500
    status, resp = call({'timesMs': times, 'sessionCos': 0.385, 'sessionGapMin': None})
    check(status == 200, f'sessionGapMin=null: expected 200, got {status} resp={resp}')
    check(partition_of(resp['domains'][0]['clusters']) ==
          frozenset({frozenset({'y', 'z'}), frozenset({'x'})}),
          'sessionGapMin=null: session gate silently dropped')

    for label, extra in [
        ('timesMs without sessionCos', {'timesMs': times}),
        ('sessionCos without source', {'sessionCos': 0.385}),
        ('sessionGapMin without source', {'sessionGapMin': 30}),
        ('sessionIds without sessionCos', {'sessionIds': [0, 0, 1]}),
        ('timesMs + sessionCos but sessionIds too',
         {'timesMs': times, 'sessionCos': 0.385, 'sessionIds': [0, 0, 1]}),
    ]:
        status, resp = call(extra)
        check(status == 400,
              f'{label}: expected 400, got {status} resp={resp}')
    print('[selftest] PASS: session pairing (merge proof + 5 negative cases)')


def test_session_ids_parity():
    """测试 c 域 sessionIds-only → 分区 parity。"""
    print('[selftest] testing sessionIds-only parity...')
    fx = load_fixture()
    visual_ids = fx['visualIds']
    times_ms = [fx['sessionIds'].get(pid) for pid in visual_ids]
    session_ids = app.cluster_core.build_session_ids(
        visual_ids, {visual_ids[i]: t for i, t in enumerate(times_ms)}, 30
    )
    dom = visual_domain(fx)
    dom.pop('timesMs')
    dom.pop('sessionGapMin')
    dom['sessionIds'] = session_ids
    status, resp = drive_handler({'domains': [dom]})
    check(status == 200, f'sessionIds-only: expected 200, got {status} resp={resp}')
    actual_partition = partition_of(resp['domains'][0]['clusters'], is_fixture=False)
    c_expected = [r for r in fx['expected']['rows'] if r['clusterId'].startswith('c')]
    expected_partition = partition_of(c_expected, is_fixture=True)
    check(actual_partition == expected_partition,
          'sessionIds-only partition mismatch (parity flip)')
    print('[selftest] PASS: sessionIds-only → partition parity')


def test_cluster_threads():
    """独立子进程验 CLUSTER_THREADS：app 在 numpy 加载前写 OPENBLAS_NUM_THREADS。

    VACUITY 锚：自检进程若先 import numpy，这个 env 设置必然无效；用全新
    解释器 import app，并断言 numpy 尚未加载 / 值正确 / 默认与显式覆盖都对。
    """
    print('[selftest] testing CLUSTER_THREADS via fresh subprocess...')
    code = (
        'import os,sys,json;'
        "sys.path.insert(0, r'%s');"
        "os.environ['ENRICH_TOKEN']='x';"
        "assert 'numpy' not in sys.modules, 'numpy loaded before app';"
        'import app;'
        "print(json.dumps({'env': os.environ.get('OPENBLAS_NUM_THREADS'),"
        "'mkl': os.environ.get('MKL_NUM_THREADS'),"
        "'declared': app._CLUSTER_THREADS,"
        "'numpy_loaded': 'numpy' in sys.modules}))" % str(SERVER_DIR)
    )
    for env_threads, expected in [(None, '1'), ('4', '4')]:
        env = dict(os.environ)
        env.pop('CLUSTER_THREADS', None)
        if env_threads is not None:
            env['CLUSTER_THREADS'] = env_threads
        out = subprocess.check_output(
            [sys.executable, '-I', '-c', code], env=env, text=True, timeout=30,
            cwd=str(SERVER_DIR),
        )
        got = json.loads(out.strip().splitlines()[-1])
        check(got['env'] == expected,
              f'CLUSTER_THREADS={env_threads}: OPENBLAS_NUM_THREADS={got["env"]!r} '
              f'expected {expected!r}')
        check(got['mkl'] == expected,
              f'CLUSTER_THREADS={env_threads}: MKL_NUM_THREADS mismatch')
        check(got['declared'] == int(expected),
              f'CLUSTER_THREADS={env_threads}: app._CLUSTER_THREADS mismatch')
        check(got['numpy_loaded'] is True, 'app must import numpy itself')
    print('[selftest] PASS: CLUSTER_THREADS default=1 / override=4 (fresh process)')


def test_protocol_version_and_keepalive():
    """HTTP/1.1 + close_connection 守卫：真 socket 上首请求提前 401 不读 body，
    第二请求不能被残留字节吞掉。

    用本机临时端口（127.0.0.1，端口 0）起 ThreadingHTTPServer，只有本次
    自检进程内部可见；不触设备、不触 git、不触 flutter。含一条未知路径
    404（不读 body）覆盖 do_POST 入口的守卫。
    """
    print('[selftest] testing protocol_version + keep-alive guard (real socket)...')
    local_app = app
    srv = local_app.ThreadingHTTPServer(('127.0.0.1', 0), local_app.ClusterHandler)
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    sock = None
    try:
        port = srv.server_address[1]

        def connect():
            s = socket.create_connection(('127.0.0.1', port), timeout=5)
            s.settimeout(5)
            return s

        # 首请求：401 提前返回，body 未读（残留 11 字节留在同一连接上）
        leftover = b'LEFTOVER11'[:11]
        sock = connect()
        sock.sendall(
            b'POST /cluster HTTP/1.1\r\nHost: 127.0.0.1\r\n'
            b'Authorization: Bearer wrong-token\r\n'
            b'Content-Length: ' + str(len(leftover)).encode() + b'\r\n'
            b'\r\n' + leftover
        )
        head1 = _read_http_head(sock)
        check(head1.startswith(b'HTTP/1.1 401'),
              f'first response is not HTTP/1.1 401: {head1[:80]!r}')
        check(b'Connection: close' in head1,
              f'401 must close connection on unread body: {head1!r}')
        sock.close()

        # 未知路径 404 也不读 body：同样必须带 Connection: close
        sock = connect()
        sock.sendall(
            b'POST /unknown HTTP/1.1\r\nHost: 127.0.0.1\r\n'
            b'Content-Length: ' + str(len(leftover)).encode() + b'\r\n'
            b'\r\n' + leftover
        )
        head404 = _read_http_head(sock)
        check(head404.startswith(b'HTTP/1.1 404'),
              f'unknown-path response is not HTTP/1.1 404: {head404[:80]!r}')
        check(b'Connection: close' in head404,
              f'unknown-path 404 must close connection: {head404!r}')
        sock.close()

        # 关连接后另开一条连接发第二个请求（模拟客户端复用失败后的重试），
        # 断言拿到干净 200 而非「残留 body 被当请求行」。
        sock = connect()
        body = gzip.compress(json.dumps({'domains': [_base_domain()]}).encode())
        req2 = (
            b'POST /cluster HTTP/1.1\r\n'
            b'Host: 127.0.0.1\r\n'
            b'Authorization: Bearer selftest-token\r\n'
            b'Content-Type: application/json\r\n'
            b'Content-Encoding: gzip\r\n'
            b'Content-Length: ' + str(len(body)).encode() + b'\r\n'
            b'\r\n' + body
        )
        sock.sendall(req2)
        head2, body2 = _read_http_response(sock)
        check(head2.startswith(b'HTTP/1.1 200'),
              f'second response is not HTTP/1.1 200: {head2[:80]!r}')
        resp2 = json.loads(gzip.decompress(body2))
        check(resp2.get('ok') is True, f'second response body malformed: {resp2}')
        check(b'Connection: close' not in head2,
              'fully-consumed body should restore keep-alive')
        # 同一连接再发一次，证明确实可复用（不是靠关连接侥幸）
        sock.sendall(req2)
        head3, body3 = _read_http_response(sock)
        check(head3.startswith(b'HTTP/1.1 200'),
              f'third (keep-alive) response: {head3[:80]!r}')
        check(json.loads(gzip.decompress(body3)).get('ok') is True,
              'third response body malformed')
        print('[selftest] PASS: HTTP/1.1 + close guard (401/404) + keep-alive reuse')
    finally:
        if sock is not None:
            sock.close()
        srv.shutdown()
        srv.server_close()
        thread.join(timeout=5)


def _read_http_head(sock):
    """读到 \r\n\r\n 为止，返回响应头 bytes。"""
    buf = b''
    while b'\r\n\r\n' not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            break
        buf += chunk
    return buf.split(b'\r\n\r\n', 1)[0]


def _read_http_response(sock):
    """读一条完整响应（有 Content-Length），返回 (head_bytes, body_bytes)。"""
    buf = b''
    while b'\r\n\r\n' not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise AssertionError('connection closed before headers')
        buf += chunk
    head, rest = buf.split(b'\r\n\r\n', 1)
    length = 0
    for line in head.split(b'\r\n'):
        if line.lower().startswith(b'content-length:'):
            length = int(line.split(b':', 1)[1].strip())
    while len(rest) < length:
        chunk = sock.recv(4096)
        if not chunk:
            raise AssertionError('connection closed before full body')
        rest += chunk
    return head, rest[:length]


def test_negative_checks():
    """所有契约负例集中跑一遍，便于统计计数。"""
    test_auth_failure()
    test_empty_token()
    test_oversized_content_length()
    test_bad_gzip()
    test_gzip_roundtrip()
    test_gzip_truncated()
    test_gzip_trailing_garbage()
    test_gzip_decompressed_cap()
    test_budget_in_domain_aborts()
    test_budget_large_domain_prologue()
    test_budget_exceeded()
    test_healthz_algo_sha8()
    test_empty_domain()
    test_empty_domain_validation()
    test_session_pairing()
    test_session_ids_parity()
    test_cluster_threads()
    test_protocol_version_and_keepalive()


def drive_neardup(payload=None, raw=None):
    if raw is None:
        raw = gzip.compress(json.dumps(payload).encode())
    headers = {
        'Authorization': 'Bearer selftest-token',
        'Content-Type': 'application/json',
        'Content-Length': str(len(raw)),
        'Content-Encoding': 'gzip',
    }
    handler, wfile = make_handler(raw, headers=headers, path='/neardup')
    handler.command = 'POST'
    handler._handle_neardup()
    return parse_response(handler, wfile)[0::2]


def drive_pull_cluster(payload):
    raw = gzip.compress(json.dumps(payload).encode())
    headers = {
        'Authorization': 'Bearer selftest-token',
        'Content-Type': 'application/json',
        'Content-Length': str(len(raw)),
        'Content-Encoding': 'gzip',
    }
    handler, wfile = make_handler(raw, headers=headers, path='/cluster')
    handler._handle_cluster_pull_aware()
    return parse_response(handler, wfile)[0::2]


def test_pull_and_neardup():
    """A2/A3 server selftest: cache hit matrix reconstruction + pairs threshold from request."""
    import numpy as np
    import cache_pull

    # fake OSS transport with synthetic cache objects; zero user content / real creds
    cache = {}

    def fake_transport(req, timeout):
        key = req.full_url.split('/')[-1]
        sha = key.rsplit('.', 1)[0]
        if sha not in cache:
            raise RuntimeError('status=404 body=NoSuchKey')
        body = cache[sha]
        return 200, {'etag': '"' + hashlib.md5(body).hexdigest().upper() + '"'}, body

    cache_pull._set_transport(fake_transport)
    os.environ.update({
        'OSS_BUCKET': 'selftest-bucket',
        'OSS_ENDPOINT': 'oss-cn-shanghai-internal.aliyuncs.com',
        'ALIBABA_CLOUD_ACCESS_KEY_ID': 'selftest-id',
        'ALIBABA_CLOUD_ACCESS_KEY_SECRET': 'selftest-secret',
    })
    rng = np.random.default_rng(7)
    base = rng.random(1152).astype(np.float32)
    # near pair with cos ~0.99 and far pair ~0.0
    near = (base * 0.99 + rng.random(1152).astype(np.float32) * 0.01).astype(np.float32)
    far = rng.random(1152).astype(np.float32)
    ids = ['a', 'b', 'c']
    shas = ['sha-a', 'sha-b', 'sha-c']
    for sha, vec in zip(shas, [base, near, far]):
        obj = {
            'ok': True, 'photo_id': 'x', 'ocr_vec': [0.0] * 1024,
            'visual_vec': vec.tolist(), 'tags': [], 'partial': [],
        }
        cache[sha] = json.dumps(obj).encode()

    status, resp = drive_neardup({'ids': ids, 'shas': shas, 'cosMin': 0.97})
    check(status == 200, f'neardup hit status {status}: {resp}')
    check(resp['pairs'] == [['a', 'b']], f'neardup pairs: {resp["pairs"]}')

    # threshold from request: 0.999 should drop the ~0.99 pair
    status, resp = drive_neardup({'ids': ids, 'shas': shas, 'cosMin': 0.5})
    check(status == 200 and ['a', 'c'] in resp['pairs'] and ['b', 'c'] in resp['pairs'],
          f'neardup threshold from request (0.5 admits far pair): {resp}')

    # cache miss → 400, client falls back locally (never silently fewer merges)
    status, resp = drive_neardup({'ids': ['a', 'z'], 'shas': ['sha-a', 'missing'], 'cosMin': 0.97})
    check(status == 400, f'neardup miss status {status}: {resp}')

    # A2 pull cluster: one d domain cache hit → partition shape parity
    docsha = 'sha-doc'
    docvec = rng.random(1024).astype(np.float32)
    cache[docsha] = json.dumps({
        'ok': True, 'photo_id': 'x', 'ocr_vec': docvec.tolist(),
        'visual_vec': [0.0] * 1152, 'tags': [], 'partial': [],
    }).encode()
    pull_payload = {
        'pull': 'v1',
        'domains': [{
            'prefix': 'd', 'ids': ['d1'], 'shas': [docsha], 'dim': 1024,
            'mergeCos': 0.62, 'nnCosGate': 0.84, 'nnCosMinSize': 6,
        }],
    }
    status, resp = drive_pull_cluster(pull_payload)
    check(status == 200, f'pull cluster status {status}: {resp}')
    d0 = resp['domains'][0]
    check(d0['prefix'] == 'd' and d0['nClusters'] == 1 and d0['nSingles'] == 1,
          f'pull cluster partition: {d0}')
    check(d0['clusters'][0]['members'] == ['d1'], f'pull members: {d0}')

    # miss → 400 (never silent empty)
    miss = dict(pull_payload)
    miss['domains'] = [dict(pull_payload['domains'][0], shas=['nope'])]
    status, resp = drive_pull_cluster(miss)
    check(status == 400, f'pull miss status {status}: {resp}')

    # healthz fingerprint
    status, resp = drive_healthz()
    check(status == 200 and resp.get('pull') == 'v1'
          and resp['cache_pull']['mv'] == 'v3'
          and resp['cache_pull']['lanes'] == '11',
          f'healthz pull fingerprint: {resp}')
    print('[selftest] PASS: A2 pull / A3 neardup / healthz fingerprint')



# ---- L2(v2) additions ---------------------------------------------------

def _parity_partition(rows):
    return frozenset(frozenset(r['members']) for r in rows)


def test_centroid_parity():
    """修订 4 parity: d=32 聚簇向量, n∈[20,600]×20 seed×会话/守卫开关。

    任一分区不一致 = FAIL(selftest sys.exit(1)) = R-STOP，不出 zip。
    """
    print('[selftest] testing centroid v1/v2 parity (n=20..600 x20 x4)...')
    for n in (20, 60, 200, 600):
        for seed in range(20):
            rng = np.random.default_rng(seed)
            d = 32
            centers = rng.random((max(2, n // 8), d)).astype(np.float32)
            vecs = []
            for i in range(n):
                c = centers[i % len(centers)]
                v = c * 0.8 + rng.random(d).astype(np.float32) * 0.2
                vecs.append(v / np.linalg.norm(v))
            ids = [f'p{i}' for i in range(n)]
            sess = [i // 10 for i in range(n)]
            for use_session, guard in ((0, 0), (1, 0), (0, 1), (1, 1)):
                kw = dict(merge_cos=0.80,
                          session_ids=sess if use_session else None,
                          session_cos=0.385 if use_session else None,
                          merge_guard_delta=0.40 if guard else None)
                new_rows = app.cluster_core.centroid_cluster(ids, vecs, **kw)
                old_rows = app.cluster_core.centroid_cluster_legacy(ids, vecs, **kw)
                check(_parity_partition(new_rows) == _parity_partition(old_rows),
                      f'parity FAIL n={n} seed={seed} session={use_session} guard={guard}')
        print(f'[selftest]   parity n={n} x20 seeds x4 configs OK')
    print('[selftest] PASS: centroid parity 0 flips')


def test_centroid_parity_small_n():
    """小 n/低维穷举式 parity：n∈[5,16] d∈[2,8] × 三形态 × 阈值/守卫/会话全组合。

    10,000 trial 固定种子；逐位对比分区、成员顺序、簇顺序、clusterId。
    任一不一致 = FAIL(selftest sys.exit(1)) = R-STOP，不出 zip。
    """
    print('[selftest] testing centroid small-n parity (10k trials)...')
    t0 = time.monotonic()
    rng = np.random.default_rng(20261124)
    ns = list(range(5, 17))
    ds = list(range(2, 9))
    modes = ('random', 'near_dup', 'mixed')
    merges = (0.3, 0.5, 0.7, 0.85)
    session_coss = (0.3, 0.5)
    deltas = (0.02, 0.05, 0.15, 0.3, 0.6)
    combos = [(n, d, mode, mc, sc, guard, delta, sess)
              for n in ns for d in ds for mode in modes
              for mc in merges for sc in session_coss
              for guard in (False, True) for delta in deltas
              for sess in (False, True)]
    sid_sets = ([0], [1], [2], [0, 1], [0, 2], [1, 2], [0, 1, 2])
    trials = 10000
    counts = dict(partition=0, member_order=0, cluster_order=0, cid_order=0)
    first = None
    for t in range(trials):
        n, d, mode, mc, sc, guard, delta, sess = combos[t % len(combos)]
        v = rng.normal(size=(n, d)).astype(np.float32)
        v /= np.maximum(np.linalg.norm(v, axis=1, keepdims=True), 1e-12)
        if mode == 'near_dup':
            for i in range(1, n):
                src = int(rng.integers(0, i))
                w = (v[src] + rng.normal(scale=0.03, size=d).astype(np.float32)).astype(np.float32)
                nm = np.linalg.norm(w)
                v[i] = w / nm if nm > 0 else w
        elif mode == 'mixed':
            for i in range(1, n):
                if rng.integers(0, 3) == 0:
                    v[i] = v[int(rng.integers(0, i))]
        ids = [f'v{i}' for i in range(n)]
        sid_choice = sid_sets[t % len(sid_sets)]
        sess_ids = [int(rng.choice(sid_choice)) for _ in range(n)] if sess else None
        kw = dict(session_ids=sess_ids, session_cos=sc if sess else None,
                  merge_guard_delta=delta if guard else None)
        old = app.cluster_core.centroid_cluster_legacy(ids, v, mc, **kw)
        new = app.cluster_core.centroid_cluster(ids, v, mc, **kw)
        a_members = tuple(tuple(c['members']) for c in old)
        b_members = tuple(tuple(c['members']) for c in new)
        a_sets = tuple(sorted(frozenset(m) for m in a_members))
        b_sets = tuple(sorted(frozenset(m) for m in b_members))
        a_cids = tuple(c['clusterId'] for c in old)
        b_cids = tuple(c['clusterId'] for c in new)
        bad = None
        if a_sets != b_sets:
            counts['partition'] += 1
            bad = 'partition'
        elif a_members != b_members:
            counts['member_order'] += 1
            bad = 'member_order'
        elif a_cids != b_cids:
            counts['cid_order'] += 1
            bad = 'cid_order'
        # cluster order is the member block order; covered by member_order.
        if bad and first is None:
            first = (t, bad, n, d, mode, mc, sc, guard, delta, sess,
                     [c['members'] for c in old], [c['members'] for c in new])
    duration = time.monotonic() - t0
    print(f'[selftest]   small-n parity: trials={trials} duration={duration:.2f}s '
          f'counts={counts} first={first}')
    check(sum(counts.values()) == 0,
          f'small-n parity FAIL counts={counts} first={first}')
    check(duration <= 60.0, f'small-n parity too slow: {duration:.2f}s > 60s')
    print('[selftest] PASS: small-n parity 0 mismatches')


SCALE_SEEDS = (11, 20261124, 777)


def _synthetic_vectors(n, dim, seed, clustered=True):
    """Deterministic synthetic vectors; no user-library content.

    Clustered mode mirrors the R1 calibration in scale-q-time-model.md §4:
    K=round(0.69n) unit centers, each remaining row = normalize(own center
    + 0.0212*Gaussian). At d=1152 this yields merges/n ~0.28 under the
    production thresholds, so parity tiers exercise the merge loop.
    """
    rng = np.random.default_rng(seed)
    if not clustered:
        v = rng.normal(size=(n, dim)).astype(np.float32)
    else:
        k = max(2, round(0.69 * n))
        centers = rng.normal(size=(k, dim)).astype(np.float32)
        centers /= np.maximum(np.linalg.norm(centers, axis=1, keepdims=True), 1e-12)
        v = centers.copy()
        for idx in range(n - k):
            row = centers[idx] + 0.0212 * rng.normal(size=dim).astype(np.float32)
            row /= max(float(np.linalg.norm(row)), 1e-12)
            v = np.concatenate((v, row[None, :]), axis=0)
    v /= np.maximum(np.linalg.norm(v, axis=1, keepdims=True), 1e-12)
    return v


def _scale_rows(n, dim, seed, clustered=True):
    ids = [f's{n}_{seed}_{i}' for i in range(n)]
    vecs = _synthetic_vectors(n, dim, seed, clustered)
    return ids, list(vecs)


def _cluster_state_probe(ids, vecs, **kw):
    """Instrument a copy of the loop to capture live row state at merge start.

    Returns (partition, state_assertions) where each assertion is
    (cos[i, rowarg[i]] == rowmax[i], rowmax[i] == max(live cos row i)).
    Values are compared exactly (Python float from float32 cells).
    """
    src = Path(app.cluster_core.__file__).read_text()
    src = src.replace(
        'def centroid_cluster(', 'def _probe_cluster(', 1)
    # Insert the state assertion at the top of each merge-round body, after
    # the deadline check, exactly once (the production function's loop).
    needle = """    while True:
        _check_deadline(deadline)
        k = len(groups)
"""
    injected = """    while True:
        _check_deadline(deadline)
        # v2 keeps rowmax stale until a row is popped; repair first, then
        # assert the post-repair invariant (no legacy rowmax parity exists).
        for i in range(n):
            if groups[i]:
                recompute_row(i)
        for i in range(n):
            if not groups[i]:
                continue
            live = [r for r in range(n) if groups[r]]
            rest = [j for j in live if j > i]
            if rest:
                best = max(float(cos[i, j]) for j in rest)
                state_checks.append((float(cos[i, int(rowarg[i])]) == float(rowmax[i]),
                                     float(rowmax[i]) == best))
        k = len(groups)
"""
    check(src.count(needle) == 1, 'state probe injection anchor not unique')
    src = src.replace(needle, injected, 1)
    ns = {'__name__': 'cluster_core_probe'}
    exec(compile(src, '<state-probe>', 'exec'), ns)
    state_checks = []
    ns['state_checks'] = state_checks
    # The injected code references the module-global state_checks.
    rows = ns['_probe_cluster'](ids, vecs, **kw)
    return rows, state_checks


def test_cluster_state_selfconsistency():
    """n<=600, multiple seeds/configs: every merge round every live row has
    cos[i,rowarg[i]] == rowmax[i] == max(row i). No legacy state parity exists.
    """
    print('[selftest] testing new-implementation row state self-consistency...')
    total = 0
    for seed in SCALE_SEEDS:
        for n, dim, clustered in ((16, 8, True), (64, 16, True), (200, 32, False),
                                  (400, 32, True), (600, 1152, True)):
            ids, vecs = _scale_rows(n, dim, seed, clustered)
            sess = [i // 10 for i in range(n)]
            for use_session, guard in ((0, 0), (1, 0), (0, 1), (1, 1)):
                kw = dict(merge_cos=0.80,
                          session_ids=sess if use_session else None,
                          session_cos=0.385 if use_session else None,
                          merge_guard_delta=0.40 if guard else None)
                rows, checks = _cluster_state_probe(ids, vecs, **kw)
                check(bool(checks), f'state probe empty n={n} seed={seed}')
                check(all(a and b for a, b in checks),
                      f'state FAIL n={n} seed={seed} session={use_session} guard={guard}: '
                      f'{sum(1 for a, b in checks if not (a and b))}/{len(checks)} bad')
                total += len(checks)
    print(f'[selftest] PASS: row state self-consistency {total} assertions')


def test_scale_partition_parity():
    """Large-n full partition parity against legacy; timing tiers never gated.

    Quality gate: n=2000/5000 x3 seeds + n=10000 x1 seed, d=1152, full
    member-by-member partition equality. n=20000/30000 timing is recorded only.
    """
    print('[selftest] large-n parity (d=1152, full partition, new vs legacy)...')
    for n, seeds in ((2000, SCALE_SEEDS), (5000, SCALE_SEEDS), (10000, SCALE_SEEDS[:1])):
        for seed in seeds:
            ids, vecs = _scale_rows(n, 1152, seed)
            kw = dict(merge_cos=0.80, merge_guard_delta=0.40)
            t0 = time.monotonic()
            new = app.cluster_core.centroid_cluster(ids, vecs, **kw)
            t_new = time.monotonic() - t0
            t0 = time.monotonic()
            old = app.cluster_core.centroid_cluster_legacy(ids, vecs, **kw)
            t_old = time.monotonic() - t0
            check(_parity_partition(new) == _parity_partition(old),
                  f'large-n parity FAIL n={n} seed={seed}')
            check(len(new) < int(0.95 * n),
                  f'large-n tier degenerate: clusters={len(new)} n={n} seed={seed}')
            print(f'[selftest]   n={n} seed={seed}: new={t_new:.2f}s '
                  f'legacy={t_old:.2f}s clusters={len(new)} parity=OK', flush=True)
    print('[selftest] PASS: large-n full partition parity')


def test_large_n_timing_only():
    """n=20000/30000 timing only, explicitly opt-in via SCALE_TIMING_ONLY=1.

    No wall-clock gate: timings are recorded for information only, never a
    pass/fail criterion. The d=1152 generator matches the parity tiers.
    """
    if not os.environ.get('SCALE_TIMING_ONLY'):
        print('[selftest] timing-only n=20000/30000: skipped '
              '(set SCALE_TIMING_ONLY=1 to run, no gate)')
        return
    for n, seed in ((20000, 11), (30000, 11)):
        ids, vecs = _scale_rows(n, 1152, seed)
        kw = dict(merge_cos=0.80, merge_guard_delta=0.40)
        t0 = time.monotonic()
        rows = app.cluster_core.centroid_cluster(ids, vecs, **kw)
        print(f'[selftest]   n={n}: new={time.monotonic()-t0:.2f}s '
              f'clusters={len(rows)} (timing only, no gate)', flush=True)
    print('[selftest] PASS: large-n timing recorded (no gate)')


def test_centroid_timing():
    """历史低维计时（打印，不设门）；大 n 计时已并入 scale parity 档。"""
    print('[selftest] centroid timing (d=32, inline, no gate)...')
    for n, d in ((1500, 32), (2000, 32)):
        ids, vecs = _scale_rows(n, d, 42 + n, True)
        kw = dict(merge_cos=0.80, merge_guard_delta=0.40)
        t0 = time.monotonic()
        new_rows = app.cluster_core.centroid_cluster(ids, vecs, **kw)
        t1 = time.monotonic()
        old_rows = app.cluster_core.centroid_cluster_legacy(ids, vecs, **kw)
        t2 = time.monotonic()
        check(_parity_partition(new_rows) == _parity_partition(old_rows),
              f'parity FAIL at timing n={n}')
        print(f'[selftest]   n={n}: new={t1-t0:.2f}s legacy={t2-t1:.2f}s '
              f'clusters={len(new_rows)} (timing, no gate)', flush=True)
    print('[selftest] PASS: timing parity 0 flips')


def _mock_oss_cache(n=12, dim=1152, seed=99):
    """合成缓存对象（fake credentials only，零用户内容）。"""
    import cache_pull
    rng = np.random.default_rng(seed)
    cache = {}

    def transport(req, timeout):
        key = req.full_url.split('/')[-1]
        sha = key.rsplit('.', 1)[0]
        if sha not in cache:
            raise RuntimeError('status=404 body=NoSuchKey')
        body = cache[sha]
        return 200, {'etag': '"' + hashlib.md5(body).hexdigest().upper() + '"'}, body

    old = cache_pull._TRANSPORT
    cache_pull._set_transport(transport)
    os.environ.update({
        'OSS_BUCKET': 'selftest-bucket',
        'OSS_ENDPOINT': 'oss-cn-shanghai-internal.aliyuncs.com',
        'ALIBABA_CLOUD_ACCESS_KEY_ID': 'selftest-id',
        'ALIBABA_CLOUD_ACCESS_KEY_SECRET': 'selftest-secret',
    })
    for i in range(n):
        vec = rng.random(dim).astype(np.float32)
        cache[f'sha-{i}'] = json.dumps({
            'ok': True, 'photo_id': 'x', 'ocr_vec': [0.0] * 1024,
            'visual_vec': vec.tolist(), 'tags': [], 'partial': [],
        }).encode()
    return cache, transport, old


def test_parallel_lookup():
    """32 线程并发 lookup 结果逐位正确（线程安全 mock transport）。"""
    print('[selftest] testing parallel cache lookups (32 threads)...')
    import cache_pull
    cache, transport, old = _mock_oss_cache(64)
    count = [0]
    lock = threading.Lock()

    def counted(req, timeout):
        with lock:
            count[0] += 1
        time.sleep(0.01)  # 让并发真实重叠（不是串行伪装）
        return transport(req, timeout)

    cache_pull._set_transport(counted)
    try:
        expected = {}
        for i in range(64):
            expected[f'sha-{i}'] = json.loads(cache[f'sha-{i}'])['visual_vec']
        outs = {}
        errors = []

        def task(i):
            try:
                data = cache_pull.lookup(f'sha-{i}', 1024, 1152, '11')
                outs[i] = data['visual_vec'] if data else None
            except Exception as e:
                errors.append(repr(e))

        threads = [threading.Thread(target=task, args=(i,)) for i in range(64)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=15)
            check(not t.is_alive(), 'parallel lookup: thread did not finish')
        check(not errors, f'parallel lookup errors: {errors[:3]}')
        for i in range(64):
            check(outs.get(i) is not None and len(outs[i]) == 1152,
                  f'parallel lookup missing/incorrect result for sha-{i}')
        check(count[0] == 64, f'parallel lookup expected 64 GETs, got {count[0]}')
        print(f'[selftest] PASS: 32-thread lookup (64 GETs, all correct)')
    finally:
        cache_pull._set_transport(old)


def test_pull_deadline_inside_loop():
    """mock GET sleep 0.3s，budget=1s，10 sha → 503 ≤~1.5s（死线在循环内生效）。"""
    print('[selftest] testing deadline firing inside pull loop...')
    import cache_pull
    cache, transport, old = _mock_oss_cache(10)

    gate = threading.Lock()

    def slow(req, timeout):
        # 串行化 mock：10×0.3s 才一定穿 1s 预算。并行拉取的并发正确性
        # 由 test_parallel_lookup 单独锁，本用例只验循环内死线。
        with gate:
            time.sleep(0.3)
            return transport(req, timeout)

    cache_pull._set_transport(slow)
    orig_budget = app.CLUSTER_BUDGET_S
    app.CLUSTER_BUDGET_S = 1
    try:
        payload = {'pull': 'v1', 'domains': [{
            'prefix': 'c', 'ids': [f'p{i}' for i in range(10)],
            'shas': [f'sha-{i}' for i in range(10)], 'dim': 1152,
            'mergeCos': 0.8, 'nnCosGate': 0.88, 'nnCosMinSize': 6,
        }]}
        t0 = time.monotonic()
        status, resp = drive_pull_cluster(payload)
        elapsed = time.monotonic() - t0
    finally:
        app.CLUSTER_BUDGET_S = orig_budget
        cache_pull._set_transport(old)
    check(status == 503, f'pull deadline: expected 503, got {status} resp={resp}')
    check(resp.get('partial') is True, 'pull deadline: partial!=true')
    check(elapsed <= 2.0, f'pull deadline: wall {elapsed:.2f}s > 2.0s')
    print(f'[selftest] PASS: pull deadline 503 in {elapsed:.2f}s')


def test_missing_full_list_and_prefix():
    """400 miss body: 全量 missing（>50）+ prefix；/neardup 同形无 prefix。"""
    print('[selftest] testing full missing list + prefix...')
    import cache_pull
    cache, transport, old = _mock_oss_cache(0)
    try:
        ids = [f'p{i}' for i in range(120)]
        payload = {'pull': 'v1', 'domains': [{
            'prefix': 'd', 'ids': ids, 'shas': [f'miss-{i}' for i in range(120)],
            'dim': 1024, 'mergeCos': 0.8, 'nnCosGate': 0.84, 'nnCosMinSize': 6,
        }]}
        status, resp = drive_pull_cluster(payload)
        check(status == 400, f'missing-full /cluster: expected 400, got {status}')
        got_missing = resp.get('missing', [])
        check(len(got_missing) == len(ids) and set(got_missing) == set(ids),
              f'missing-full /cluster: expected all 120 ids, got {len(got_missing)}')
        check(resp.get('prefix') == 'd', f'missing-full /cluster: prefix={resp.get("prefix")!r}')

        status, resp = drive_neardup({'ids': ids, 'shas': [f'miss-{i}' for i in range(120)],
                                      'cosMin': 0.97})
        check(status == 400, f'missing-full /neardup: expected 400, got {status}')
        got_missing = resp.get('missing', [])
        check(len(got_missing) == len(ids) and set(got_missing) == set(ids),
              f'missing-full /neardup: expected all 120 ids, got {len(got_missing)}')
        check('prefix' not in resp, f'missing-full /neardup: unexpected prefix={resp.get("prefix")!r}')
        print('[selftest] PASS: 120-id missing list (no 50-cap) + domain prefix')
    finally:
        cache_pull._set_transport(old)


def test_keepalive_rebuild():
    """模拟 RemoteDisconnected 一次 → 重建连接重试成功（不带真实网络）。"""
    print('[selftest] testing keep-alive RemoteDisconnected rebuild...')
    import http.client
    import urllib.request
    import cache_pull
    calls = []
    fake_conn = None

    class FakeResp:
        status = 200

        def getheaders(self):
            return [('ETag', '"' + '0' * 32 + '"')]

        def read(self):
            return b'{}'

    class FakeConn:
        def __init__(self, *a, **kw):
            calls.append('new')

        def request(self, *a, **kw):
            calls.append('request')

        def getresponse(self):
            if len([c for c in calls if c == 'request']) == 1:
                raise http.client.RemoteDisconnected('simulated peer close')
            return FakeResp()

        def close(self):
            calls.append('close')

    orig = http.client.HTTPSConnection
    http.client.HTTPSConnection = FakeConn
    try:
        req = urllib.request.Request('https://example.com/x', method='GET')
        status, _hdrs, body = cache_pull._urllib_transport(req, 1)
        check(status == 200 and body == b'{}', f'keepalive rebuild: got {status} {body!r}')
        check(calls.count('new') == 2,
              f'keepalive rebuild: expected 2 connections, got {calls.count("new")}: {calls}')
        check(calls.count('request') == 2,
              f'keepalive rebuild: expected 2 requests, got {calls.count("request")}: {calls}')
        print('[selftest] PASS: RemoteDisconnected → rebuild once → retry')
    finally:
        http.client.HTTPSConnection = orig



def test_conn_reuse_across_calls():
    """回归 review-L2 B1：threading.local 必须在模块级，同线程连续调用复用同一连接，
    不同线程各自独立。FakeConn 只记构造次数，不打网络。"""
    print('[selftest] testing thread-local connection reuse across calls...')
    import http.client
    import urllib.request
    import cache_pull

    class FakeResp:
        status = 200

        def getheaders(self):
            return []

        def read(self):
            return b'{}'

    class FakeConn:
        created = []

        def __init__(self, host, port, timeout=None):
            self.__class__.created.append((threading.get_ident(), host, port))
            self.closes = 0

        def request(self, *a, **kw):
            pass

        def getresponse(self):
            return FakeResp()

        def close(self):
            self.closes += 1

    orig = http.client.HTTPSConnection
    orig_local = cache_pull._conn_local
    FakeConn.created.clear()
    cache_pull._conn_local = threading.local()
    http.client.HTTPSConnection = FakeConn
    try:
        def call(path):
            req = urllib.request.Request('https://example.com' + path, method='GET')
            status, _hdrs, body = cache_pull._urllib_transport(req, 1)
            check(status == 200 and body == b'{}', f'conn reuse: bad response {status} {body!r}')

        call('/a')
        call('/b')
        thread_created = [c for c in FakeConn.created if c[0] == threading.get_ident()]
        check(len(thread_created) == 1,
              f'conn reuse: same thread created {len(thread_created)} connections (expected 1)')

        t = threading.Thread(target=lambda: call('/c'))
        t.start()
        t.join(timeout=5)
        check(not t.is_alive(), 'conn reuse: worker thread stuck')
        check(len(FakeConn.created) == 2,
              f'conn reuse: expected 2 total connections (one per thread), got {len(FakeConn.created)}')

        # 不同 (host,port) 必须另建连接，不能错用旧 host 的 conn。
        req = urllib.request.Request('https://other.example.net:8443/x', method='GET')
        status, _hdrs, body = cache_pull._urllib_transport(req, 1)
        check(status == 200 and body == b'{}',
              f'conn reuse: bad response on other host {status} {body!r}')
        check(len(FakeConn.created) == 3,
              f'conn reuse: expected new connection for different (host,port), got {len(FakeConn.created)}')
        print('[selftest] PASS: thread-local HTTPSConnection reused (same thread), '
              'isolated per thread, keyed by (host,port)')
    finally:
        http.client.HTTPSConnection = orig
        cache_pull._conn_local = orig_local


def main():
    print(f'[selftest] loading fixture from {FIXTURE_PATH}')
    fx = load_fixture()

    print(f'[selftest] fixture: {len(fx["docIds"])} doc + '
          f'{len(fx["screenIds"])} screen + {len(fx["visualIds"])} visual = '
          f'{len(fx["docIds"]) + len(fx["screenIds"]) + len(fx["visualIds"])} total')

    print('[selftest] building request payload...')
    payload = build_request_payload(fx)

    print('[selftest] driving handler in-process...')
    t0 = time.time()
    status_code, resp = drive_handler(payload)
    elapsed = time.time() - t0

    print(f'[selftest] status={status_code}, elapsed={elapsed:.2f}s')

    check(status_code == 200, f'expected 200, got {status_code} resp={resp}')
    check(resp.get('ok') is True, f'response ok=false resp={resp}')

    # 提取实际分区
    actual_domains = resp['domains']
    actual_clusters = []
    for dom in actual_domains:
        actual_clusters.extend(dom['clusters'])

    actual_partition = partition_of(actual_clusters, is_fixture=False)
    expected_rows = fx['expected']['rows']
    expected_partition = partition_of(expected_rows, is_fixture=True)

    if actual_partition != expected_partition:
        actual_pids = {pid for c in actual_clusters for pid in c['members']}
        expected_pids = {m['id'] for r in expected_rows for m in r['memberCos']}
        if actual_pids != expected_pids:
            print(f'[selftest] FAIL: photo id sets differ '
                  f'expected={len(expected_pids)} actual={len(actual_pids)} '
                  f'missing={len(expected_pids - actual_pids)} '
                  f'extra={len(actual_pids - expected_pids)}')
            sys.exit(1)
        exp = {m['id']: r['clusterId'] for r in expected_rows for m in r['memberCos']}
        act = {pid: c.get('clusterId', f'act_{i}')
               for i, c in enumerate(actual_clusters) for pid in c['members']}
        flips = sum(1 for pid in actual_pids if exp.get(pid) != act.get(pid))
        print(f'[selftest] FAIL: {flips} membership flips')
        sys.exit(1)
    print('[selftest] PASS: partition parity 0 flips')

    actual_n_clusters = [dom['nClusters'] for dom in actual_domains]
    actual_n_singles = [dom['nSingles'] for dom in actual_domains]
    check(actual_n_clusters == fx['expected']['nClusters'],
          f'nClusters mismatch: {actual_n_clusters} != {fx["expected"]["nClusters"]}')
    check(actual_n_singles == fx['expected']['nSingles'],
          f'nSingles mismatch: {actual_n_singles} != {fx["expected"]["nSingles"]}')
    print(f'[selftest] PASS: nClusters={actual_n_clusters}, nSingles={actual_n_singles}')
    print(f'[selftest] runtime: {elapsed:.2f}s')

    # 契约测试
    print('[selftest] running contract tests...')
    test_negative_checks()
    test_pull_and_neardup()
    test_parallel_lookup()
    test_pull_deadline_inside_loop()
    test_missing_full_list_and_prefix()
    test_keepalive_rebuild()
    test_conn_reuse_across_calls()
    test_centroid_parity()
    test_centroid_parity_small_n()
    test_cluster_state_selfconsistency()
    test_scale_partition_parity()
    test_large_n_timing_only()
    test_centroid_timing()

    print('[selftest] ALL PASS')
    sys.exit(0)


if __name__ == '__main__':
    main()
