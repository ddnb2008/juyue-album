#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""album-enrich-fc：聚合 FC（2026-09-17；2026-09-23 视觉泳道 WeMM→tongyi）。

端侧一次上传原图 → 并行两路：OCR FC（内网）+ tongyi 视觉嵌入（MaaS
公网，出网付费但分位/库）→ 聚合返回 visual_vec(1152) + tags(Top15,
tongyi 空间 × ram 词表) + main_tag(8 锚 argmax, tongyi_anchors_v2)
+ ocr{text,...} + ocr_vec。tag 矩阵/锚为 tongyi 空间 npy 随包资产，
过滤阈值交消费方（tagScoreMin），FC 只出 Top15 全量。

sha→结果缓存（2026-10-16；2026-11-07 键折入泳道）：客户端附 multipart 字段
sha256（=原图 sha256）时，以 {CACHE_MV}/{lanes}/{sha256}.json 为键（lanes=
emb_ocr/emb_vis 泳道开关两位，如 11=全开）在 OSS 存取聚合结果；命中直返（省
两路下游计算）。泳道组合不同的请求各占独立键——关泳道存档（vec=None）绝无
可能被全量请求当 hit 命中（防毒化）。缓存为纯加速层，任何故障一律 fail-open
（当 miss 走原计算），绝不影响主链。响应头 x-enrich-cache: hit|miss 标示本次
是否命中。字段缺失/空 → 不读不写（旧客户端兼容）。缓存逻辑在同目录
cache_store.py，配置见其 docstring。

协议与旧 enrich_svc.py 对齐（安卓 EnrichClient 只改 URL/token）：
  POST /api/v1/enrich?w=&h=&emb_ocr=1&emb_vis=1
    multipart/form-data: photo_id (string), sha256 (string, 可选), image (bytes)
    Authorization: Bearer $ENRICH_TOKEN
  返回 {ok, photo_id, tags:[[tag,score],...]|null, top, main_tag(0-7|null),
        ocr{text,n_blocks,mean_score,density, blocks(逐块 text/score/pts,
        additive 可空:OCR FC 旧版无该键→null)}, ocr_vec(1024|null),
        visual_vec(1152|null), partial:[失败路], elapsed_ms}
  GET  /healthz   探 ocr 下游
  GET  /cachez    sha 缓存诊断（Bearer ENRICH_TOKEN；探针 PUT/GET + last_error）

环境变量（凭证类一律无默认值：缺/空 = fail-closed，绝不带默认凭证上线）：
  PORT=9000
  ENRICH_TOKEN（必填：缺/空 → 受保护端点 enrich/cachez 一律 503
    auth not configured，绝不以空 token 开门；key 只进 env 禁止进代码）
  OCR_URL/OCR_TOKEN（OCR_TOKEN 缺/空 → OCR 泳道报 partial，不崩）
  FACE_URL/FACE_TOKEN（face 班；FACE_URL 默认空=班关闭）
  WEMM_MAX_CONC=15（视觉泳道并发闸；沿用原 env 名）
  VIS_SLICE_CONC=3（长图切片请求内并行上限；置 1=完全串行回退）
  LANE_TIMEOUT_S=120（两路同）
  TONGYI_URL/TONGYI_MODEL（MaaS 多模态嵌入端点）
  TONGYI_KEY（必填：缺/空 → 视觉泳道报 partial；key 只进 env 禁止进代码）
  TAG_TOPK=15；TAG_LIST/TAG_MATRIX/ANCHORS（随包资产；*_MOUNT/*_URL
  可 OSS 覆盖, 同名 env 不带后缀）
  OSS_BUCKET/OSS_ENDPOINT + ALIBABA_CLOUD_*（sha 缓存；缺任一则缓存停用）

自检：--selftest 或 ENRICH_SELFTEST=1 → 跑离线契约自检（无网络无 OSS）；
否则按 FC bootstrap 启动 HTTP 服务。

纯标准库 + numpy（PIL 仅 _resize_for_wemm 内用）。
"""
import base64
import hmac
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent

import cache_store  # noqa: E402 —— 同目录共部署的服务端 sha 缓存模块
import vis_slice    # noqa: E402 —— 长图分片嵌入纯逻辑模块

PORT = int(os.environ.get('PORT', '9000'))
# 无默认（fail-closed）：空 → _auth_gate 对受保护端点一律 503，绝不空门开门。
ENRICH_TOKEN = os.environ.get('ENRICH_TOKEN', '')

OCR_URL = os.environ.get(
    'OCR_URL', '')
# 无默认（fail-closed）：空 → OCR 泳道 raise 进 partial（同 TONGYI_KEY 口径）。
OCR_TOKEN = os.environ.get('OCR_TOKEN', '')

# face 班（2026-10-20）：FACE_URL 默认空=班关闭（向后兼容，不报 partial 不返 faces）
FACE_URL = os.environ.get('FACE_URL', '')
FACE_TOKEN = os.environ.get('FACE_TOKEN', '')

WEMM_MAX_CONC = int(os.environ.get('WEMM_MAX_CONC', '15'))
# 切片并行（B4 T4）：单个长图请求内 K 切片的线程池上限（默认 3，与三泳道
# 执行器同量级；每 worker 仍过 VIS_SEM 全局帽，MaaS 总并发不变）。
# 回退：置 1 = 完全串行（env 变更即生效、零代码回退；FC env 变更触发实例冷启）。
VIS_SLICE_CONC = int(os.environ.get('VIS_SLICE_CONC', '3'))

LANE_TIMEOUT_S = int(os.environ.get('LANE_TIMEOUT_S', '120'))
# 泳道墙钟死线（MINOR lane-deadline）：LANE_TIMEOUT_S 是 per-socket-op 超时，
# 单条泳道最坏墙钟=切片数×重试4×op超时+退避 sleep，可越过 FC 函数超时
# （平台中途杀实例=客户端零响应）。LANE_DEADLINE_S 给每条泳道一个 wall-clock
# 预算，到期即 raise 进 partial。默认与 op 超时同值（单次调用语义不变）。
LANE_DEADLINE_S = int(os.environ.get('LANE_DEADLINE_S', str(LANE_TIMEOUT_S)))

# 请求体上限（face svc 同款，MINOR no-body-cap）：>32MB 在 rfile.read 之前
# 直接 413 拒绝（不读入内存；read+split 副本 ≈2-3× body 峰值，OOM 防线）。
MAX_BODY_BYTES = 32 * 1024 * 1024


def body_too_large(n):
    """body 体积判定（纯函数，selftest 可离线锁）：超上限 → True → 413。"""
    return n > MAX_BODY_BYTES

# 缓存条目向量维度校验口径（2026-10-16 按现役响应 schema 核实）：
#   ocr_vec  ← OCR FC 的 vec（1024）
#   visual_vec ← tongyi 视觉泳道（1152）；换 embedding 模型时随 CACHE_MV 翻版本
OCR_VEC_DIM = 1024
VIS_VEC_DIM = 1152

# ---- tongyi 视觉泳道（2026-09-23 替换 WeMM：端侧一次上传拿全）----
# 流量算账: MaaS 公网出网 ¥0.8/GB × 70KB/张 = 分位/库（私网连接
# ¥0.07/h 闲置费更贵, 已否决）。key 只进 env, 禁止进代码。
TONGYI_URL = os.environ.get(
    'TONGYI_URL',
    ''
    '/api/v1/services/embeddings/multimodal-embedding/multimodal-embedding')
TONGYI_KEY = os.environ.get('TONGYI_KEY', '')
TONGYI_MODEL = os.environ.get('TONGYI_MODEL', 'tongyi-embedding-vision-plus')
VIS_SEM = threading.Semaphore(WEMM_MAX_CONC)  # MaaS 并发闸（沿用原值）

_HEX = '0123456789abcdef'


def _valid_sha(s):
    """sha256 字段合法性：64 位十六进制（不合法→当未提供，不读不写缓存）。
    轻量防御：防畸形 sha 拼出意外的缓存对象路径。"""
    return len(s) == 64 and all(c in _HEX for c in s)


def _dead(deadline):
    """泳道墙钟死线检查：到期抛 RuntimeError（调用方捕获进 partial）。
    防单条死泳道（切片数×重试×退避）拖穿 FC 函数超时致客户端零响应。"""
    if deadline is not None and time.time() >= deadline:
        raise RuntimeError('lane deadline exceeded')


def _retry_call(fn, what, deadline=None):
    """窄瞬态重试（4 连试，退避 2/4/6/8s）：429/5xx/瞬态400 签名（MaaS
    服务端内部异常，2026-10-17 实证）重试；其余 4xx 真参数错误立即抛。
    重试耗尽抛带末次异常的 RuntimeError（链上原异常，MINOR
    retry-exhausted-loses-cause：partial 里须能看到最后一次 status/body）。"""
    last = None
    for a in range(4):
        _dead(deadline)
        try:
            return fn()
        except urllib.error.HTTPError as e:
            last = e
            if e.code == 429 or e.code >= 500 or cache_store.is_transient_400(e):
                time.sleep(2 * (a + 1))
                continue
            raise
    raise RuntimeError(f'{what} retries exhausted: {last}') from last


def tongyi_image(img_bytes, timeout=None, deadline=None):
    """tongyi 视觉向量（1152 维）：512px resize（与端侧 vectorize/
    search_lab thumbs 同口径——输入口径是排名质量根基，勿动）→
    MaaS 裸 base64 格式（552 张重嵌实证; data URI 前缀仅 rerank 要）。
    deadline：泳道墙钟死线（每尝试前检查，见 _dead）。"""
    if not TONGYI_KEY:
        raise RuntimeError('TONGYI_KEY env missing')
    b64 = base64.b64encode(_resize_for_wemm(img_bytes)).decode('ascii')
    body = json.dumps({'model': TONGYI_MODEL,
                       'input': {'contents': [{'image': b64}]}}).encode()
    t = timeout or LANE_TIMEOUT_S

    def _once():
        req = urllib.request.Request(TONGYI_URL, data=body, headers={
            'Authorization': 'Bearer ' + TONGYI_KEY,
            'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=t) as r:
            d = json.loads(r.read().decode('utf-8'))
        return np.asarray(d['output']['embeddings'][0]['embedding'],
                          dtype=np.float32)

    return _retry_call(_once, 'tongyi', deadline)


# ---- tag 体系（2026-09-23 恢复, tongyi 空间资产, zip 内置）----
# calib/tongyi_tag_matrix.npy(4585×1152) + tag_list.json + 根目录
# tongyi_anchors_v2.npy(8×1152) 打进部署包; 空间 cos 尺度低
# （全库 Top15 分数 p50=0.173——WeMM thr0.40 对应 tongyi ≈0.18,
# 过滤交消费方 naming 的 tagScoreMin, FC 只出 Top15 全量）。
# TAG_TOPK=15 是唯一真值源（MINOR tag-topk-coupling）：env 一次读取，
# 消费方 compute_tags / merge_tag_scores / 缓存侧 schema（cache_store._MAX_TAGS
# 同 env 读取）全部用它；调大不再出现「写入条目被读取端恒拒→永久 miss 空转」。
TAG_TOPK = int(os.environ.get('TAG_TOPK', '15'))


def _resolve_asset(local_name, env_mount, env_url):
    """zip 内置 → MOUNT（OSS 挂载，首启拷 /tmp）→ URL（http 下载）。"""
    local = HERE / local_name
    if local.exists():
        return local
    mount = os.environ.get(env_mount, '')
    if mount and Path(mount).exists():
        dst = Path('/tmp') / local_name
        dst.write_bytes(Path(mount).read_bytes())
        return dst
    url = os.environ.get(env_url, '')
    if url:
        dst = Path('/tmp') / local_name
        with urllib.request.urlopen(url, timeout=300) as r:
            dst.write_bytes(r.read())
        return dst
    raise RuntimeError(f'asset missing: {local_name}')


TAG_LIST = json.loads(_resolve_asset(
    'tag_list.json', 'TAG_LIST_MOUNT', 'TAG_LIST_URL').read_text(
        encoding='utf-8'))
TAG_MATRIX = np.load(_resolve_asset(
    'tongyi_tag_matrix.npy', 'TAG_MATRIX_MOUNT', 'TAG_MATRIX_URL'))
TAG_MATRIX = TAG_MATRIX / np.maximum(
    np.linalg.norm(TAG_MATRIX, axis=1, keepdims=True), 1e-9)
ANCHORS = np.load(_resolve_asset(
    'tongyi_anchors_v2.npy', 'ANCHORS_MOUNT', 'ANCHORS_URL'))
ANCHORS = ANCHORS / np.maximum(
    np.linalg.norm(ANCHORS, axis=1, keepdims=True), 1e-9)


def compute_tags(vec):
    """图像向量(tongyi 1152) → tags Top15 + 8 锚 main_tag。
    返回 (tags, top, main_tag, aerr=None)——锚是静态 npy, 无懒加载错误路。"""
    v = vec / max(float(np.linalg.norm(vec)), 1e-12)
    sims = TAG_MATRIX @ v
    order = np.argsort(-sims)[:TAG_TOPK]
    tags = [[TAG_LIST[int(i)], round(float(sims[int(i)]), 4)] for i in order]
    top = tags[0][0] if tags else None
    main_tag = int(np.argmax(ANCHORS @ v))
    return tags, top, main_tag, None


# ---- 长图切片并行（B4 T4：请求内小池 × 既有全局帽，vis_slice.py 零触碰）----

def embed_slices(slices, deadline, max_workers):
    """K 切片并行嵌入：ThreadPoolExecutor(min(K, max_workers)) 请求内小池；
    每 worker 仍 `with VIS_SEM` 后调 tongyi_image → 全局 MaaS 并发帽
    （≤WEMM_MAX_CONC）纹丝不动。vecs 按切片索引预分配槽位（D6：list 索引
    赋值 GIL 下安全），收集完按原序 stack → 浮点求和操作数顺序与串行逐位
    相同 → 并行/串行均值向量逐位一致（selftest 契约 M 锁）。任一异常在
    as_completed 收集处原样上抛（首异常传播，部分成功结果不上浮）=
    任一切片失败整条 vis 泳道 partial 契约不变。提交循环逐片 _dead
    （到点即停，不盲提交余片；每 attempt 前另有 _retry_call 内检查兜底）。"""
    vecs = [None] * len(slices)

    def _one(i, s_bytes):
        with VIS_SEM:
            vecs[i] = tongyi_image(s_bytes, deadline=deadline)

    with ThreadPoolExecutor(
            max_workers=min(len(slices), max_workers)) as ex:
        futs = []
        for i, s_bytes in enumerate(slices):
            _dead(deadline)                  # 逐片死线检查（提交前）
            futs.append(ex.submit(_one, i, s_bytes))
        for f in as_completed(futs):
            f.result()                       # 首异常在此原样上抛
    return vecs


def run_vis_lane(img, deadline):
    """视觉泳道体（B4 T4 从 do_POST lane_vis 闭包原样上提，可离线自测）：
    K==1（≤2:1 原字节直传锚路径）短路零执行器开销；K≥2 走 embed_slices
    请求内并行（墙钟 ≈ ceil(K/VIS_SLICE_CONC)×单片，受全局帽与 deadline
    封顶）；均值/tags 段与串行版同构。`[vis] long-image slices=` 打印行
    签名保留（部署探针步骤 5 以其为 T4 活性证据，禁删）。"""
    slices = vis_slice.crop_slices(img)      # ≤2:1 时=[原字节]
    if len(slices) == 1:
        _dead(deadline)                      # 切片间也受墙钟约束（原样保留）
        with VIS_SEM:
            vec = tongyi_image(slices[0], deadline=deadline)
        return vec.astype(np.float32), None  # 单切片：旧行为，tags 块走原路
    print(f'[vis] long-image slices={len(slices)}', flush=True)
    vecs = embed_slices(slices, deadline, VIS_SLICE_CONC)
    vis_vec = np.mean(np.stack(vecs), axis=0).astype(np.float32)
    per_slice = [compute_tags(v)[0] for v in vecs]   # 本机 numpy，无网络
    return vis_vec, per_slice


# ---------------- 下游调用 ----------------

def _post_bytes(url, body, token, timeout):
    req = urllib.request.Request(
        url, data=body, method='POST',
        headers={'Authorization': token if token.startswith('Bearer')
                 else 'Bearer ' + token,
                 'Content-Type': 'application/octet-stream'})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode('utf-8'))


def _resize_for_wemm(img_bytes):
    """输入缩到长边 512（512 口径供 tongyi 复用，勿动）。2026-09-17
    实测：原图 4036 tokens > 单槽 3072 → 400 exceed_context；512 口径
    ≈126 tokens 且与 P0 实验/校准向量（torch、本轮 546 张）完全同域。
    OCR 路仍用原图（小字质量）。
    内存（OOM 修复）：draft() 让 JPEG 解码器按 1/2^n 直接输出小图，
    12MP 全帧解码 36MB → 目标档 ~9MB，8 并发峰值省 ~220MB。"""
    try:
        import io as _io
        from PIL import Image
        im = Image.open(_io.BytesIO(img_bytes))
        im.draft('RGB', (1024, 1024))  # 解码期降采样（仅 JPEG 生效）
        im = im.convert('RGB')
        w, h = im.size
        scale = 512.0 / max(w, h)
        if scale < 1.0:
            im = im.resize((max(1, int(w * scale)), max(1, int(h * scale))),
                           Image.LANCZOS)
        buf = _io.BytesIO()
        im.save(buf, format='JPEG', quality=85)
        out = buf.getvalue()
        im.close()
        return out
    except Exception as e:
        print(f'[vis] resize fail, 用原图兜底: {e}', flush=True)
        return img_bytes


def call_ocr(img_bytes, w, h, embed=True, deadline=None):
    if not OCR_TOKEN:
        raise RuntimeError('OCR_TOKEN env missing')
    url = f'{OCR_URL}/api/v1/ocr?w={w}&h={h}' + ('&embed=1' if embed else '')
    # OCR 泳道同款窄瞬态重试（MINOR ocr-lane-no-retry：tongyi 泳道 4 连试
    # 而本泳道瞬态失败即 partial；2026-10-17 批已在 OCR FC 自身加同签名
    # 窄重试，本层补齐对等防线）。
    d = _retry_call(lambda: _post_bytes(url, img_bytes, OCR_TOKEN,
                                        LANE_TIMEOUT_S), 'ocr', deadline)
    if not d.get('ok'):
        raise RuntimeError('OCR FC failed: ' + str(d.get('error', '?'))[:100])
    return {
        'text': d.get('text', ''),
        'n_blocks': d.get('n_blocks', 0),
        'mean_score': d.get('mean_score', 0.0),
        'density': d.get('density', 0.0),
        # blocks 逐块载荷（B4 T3 additive 透传）：OCR FC 新版带回
        # [{text,score,pts}]，旧版无该键 → None（D2 兼容矩阵，下游零感知）。
        'blocks': d.get('blocks'),
        'ocr_vec': d.get('vec'),
    }


def face_lane(img_bytes, deadline=None):
    """face 班：POST FACE_URL multipart（image=原图 bytes），Bearer FACE_TOKEN。
    成功返回 face_json（含 faces 字段）；任何异常抛 RuntimeError 由调用方捕获进 partial。
    FACE_URL 空=班关闭，调用方应跳过（不报 partial）。
    单次调用：socket op 超时即本泳道墙钟上界；deadline 入口处同样检查（统一口径）。"""
    if not FACE_URL:
        return None
    if not FACE_TOKEN:
        raise RuntimeError('FACE_TOKEN env missing')
    _dead(deadline)
    # 构造 multipart：boundary + image field
    import io as _io
    boundary = b'----FaceBoundary' + str(int(time.time() * 1000)).encode()
    body = _io.BytesIO()
    body.write(b'--' + boundary + b'\r\n')
    body.write(b'Content-Disposition: form-data; name="image"; filename="img.jpg"\r\n')
    body.write(b'Content-Type: image/jpeg\r\n\r\n')
    body.write(img_bytes)
    body.write(b'\r\n--' + boundary + b'--\r\n')
    payload = body.getvalue()
    req = urllib.request.Request(
        FACE_URL, data=payload, method='POST',
        headers={
            'Authorization': 'Bearer ' + FACE_TOKEN,
            'Content-Type': 'multipart/form-data; boundary=' + boundary.decode('ascii'),
        })
    with urllib.request.urlopen(req, timeout=LANE_TIMEOUT_S) as r:
        return json.loads(r.read().decode('utf-8'))


# ---------------- HTTP ----------------

def _auth_gate(headers):
    """Bearer 门（/api/v1/enrich 与 /cachez 共用）。ENRICH_TOKEN 空=未配置
    → fail-closed 一律 503 auth not configured（若放空门，'Bearer ' 前缀
    比较可被请求头原样匹配 = 无鉴权，绝不发生）；已配置 → 常规 Bearer 校验
    （hmac.compare_digest 常量时间，MINOR timing-unsafe-compare；按字节
    比较，含非 ASCII 的伪造头静默拒绝而非 TypeError——face svc 同款）。
    返回 (0, None)=放行；否则 (code, body) 由调用方直接回包。"""
    if not ENRICH_TOKEN:
        return 503, {'ok': False, 'error': 'auth not configured'}
    auth = headers.get('Authorization', '')
    if not hmac.compare_digest(auth.encode('utf-8'),
                               ('Bearer ' + ENRICH_TOKEN).encode('utf-8')):
        return 401, {'ok': False, 'error': 'unauthorized'}
    return 0, None


def parse_multipart(content_type, body):
    """字节级 multipart 解析（2026-09-17 OOM 修复）：email 解析器要把
    整个 body 转 latin-1 str 再转回 bytes（2-3 倍内存），多 MB 原图 ×
    并发直接把实例顶爆。客户端是我们自己的 EnrichClient，boundary 从
    Content-Type 头取，按字节切。
    CRLF 锚定切分（MINOR naive-split）：part 边界必须以 \r\n--boundary
    出现（RFC 2046 形态），裸 boundary 字节序列落在载荷中部不再错切——
    碰撞面从任意位置缩到行首锚定。"""
    boundary = None
    for seg in content_type.split(';'):
        seg = seg.strip()
        if seg.lower().startswith('boundary='):
            boundary = seg.split('=', 1)[1].strip('"').encode('latin-1')
            break
    if not boundary:
        raise ValueError('multipart boundary missing')
    opener = b'--' + boundary            # body 开头的首 part 起始（无前置 CRLF）
    delim = b'\r\n--' + boundary         # 后续 part 边界（CRLF 锚定）
    result = {}
    parts = body.split(delim)
    for i, raw in enumerate(parts):
        if i == 0:
            # 首段 = 可选 preamble + 首个 part；合法客户端以 --boundary 开头
            if not raw.startswith(opener):
                continue                 # preamble 畸形/宽松形态 → 跳过
            raw = raw[len(opener):]
        elif raw.startswith(b'--'):
            break                        # 结束哨兵 --boundary--[CRLF]
        elif not raw.startswith(b'\r\n'):
            continue                     # 边界锚外的无法解释碎片 → 跳过
        if raw.startswith(b'\r\n'):
            raw = raw[2:]
        if raw.endswith(b'\r\n'):
            raw = raw[:-2]
        head, sep, payload = raw.partition(b'\r\n\r\n')
        if not sep:
            continue
        name = None
        for line in head.split(b'\r\n'):
            if line.lower().startswith(b'content-disposition:'):
                s = line.decode('utf-8', errors='replace')
                for kv in s.split(';'):
                    kv = kv.strip()
                    if kv.startswith('name='):
                        name = kv[5:].strip('"')
                break
        if name:
            result[name] = payload
    return result


def _parse_query(query):
    """query string → (w, h, emb_ocr, emb_vis)。w/h 非整数抛 ValueError
    （MINOR unhandled-valueerror：裸 int() 在 do_POST 未捕获 = 无响应
    连接死；调用方捕获转干净 400）。"""
    import urllib.parse
    q = urllib.parse.parse_qs(query)
    return (int(q.get('w', ['0'])[0]), int(q.get('h', ['0'])[0]),
            q.get('emb_ocr', ['1'])[0] == '1', q.get('emb_vis', ['1'])[0] == '1')


def _compute_aspect(w, h):
    """计算图片宽高比（长边/短边）。w/h 任一 ≤0 返回 1.0（不触发长图规则）。
    纯函数，可离线测试。"""
    if w <= 0 or h <= 0:
        return 1.0
    return max(w, h) / min(w, h)


def _should_recompute_cached_tall_empty(cached, aspect):
    """缓存命中时判断是否应视为 miss 重算（S2 长图缓存自愈）。
    条件：aspect > 2.0 且 ocr.text 为空/None。
    cached: 缓存条目 dict；aspect: 图片宽高比（float）。
    返回 True 表示应重算，False 表示可直返。纯函数，可离线测试。"""
    if aspect <= 2.0:
        return False
    cached_ocr = cached.get('ocr') or {}
    cached_text = cached_ocr.get('text') if isinstance(cached_ocr, dict) else None
    return not cached_text


def _should_skip_store_tall_empty(emb_ocr, resp, aspect):
    """写缓存前判断是否应跳过存储（S2 长图缓存自愈）。
    条件：emb_ocr 开启 且 aspect > 2.0 且 ocr.text 为空/None。
    emb_ocr: bool；resp: 响应 dict；aspect: 图片宽高比（float）。
    返回 True 表示应跳过存储，False 表示正常存储。纯函数，可离线测试。"""
    if not emb_ocr or aspect <= 2.0:
        return False
    resp_ocr = resp.get('ocr') or {}
    resp_text = resp_ocr.get('text') if isinstance(resp_ocr, dict) else None
    return not resp_text


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    # handler socket 超时（MINOR no-socket-timeout，face svc 同款）：客户端
    # 谎报 Content-Length 后挂起 → 读侧 60s 超时断连，工作线程不永久悬挂。
    timeout = 60

    def _send(self, code, obj, headers=None):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        if self.close_connection:
            # keep-alive 守卫（face svc 同款）：提前返回未消费 body 时必须
            # 告知客户端关连接，残留字节不能喂给同连接下一请求的解析器。
            self.send_header('Connection', 'close')
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == '/cachez':
            # 首次配 OSS 的诊断入口（会真发一次 OSS PUT 探针，故需鉴权）。
            code, obj = _auth_gate(self.headers)
            if code:
                self._send(code, obj)
                return
            self._send(200, cache_store.diagnose())
            return
        if self.path == '/healthz':
            status = {}
            for name, url in [('ocr', OCR_URL + '/healthz')]:
                try:
                    req = urllib.request.Request(
                        url, headers={'Authorization': 'Bearer ' + OCR_TOKEN})
                    urllib.request.urlopen(req, timeout=10)
                    status[name] = 'ok'
                except Exception as e:
                    status[name] = 'err:' + str(e)[:60]
            self._send(200, {'ok': True, 'svc': 'album-enrich-fc',
                             'downstream': status})
            return
        self._send(404, {'ok': False, 'error': 'not found'})

    def do_POST(self):
        # keep-alive 守卫（face svc 同款）：下面任何提前返回都不消费请求
        # body，残留字节会被同连接下一请求的解析器当请求行吞掉——先按关
        # 连接处理，body 完整读毕才恢复 keep-alive。
        self.close_connection = True
        if not self.path.startswith('/api/v1/enrich'):
            self._send(404, {'ok': False, 'error': 'not found'})
            return
        code, obj = _auth_gate(self.headers)
        if code:
            self._send(code, obj)
            return
        ct = self.headers.get('Content-Type', '')
        if 'multipart/form-data' not in ct:
            self._send(400, {'ok': False, 'error': 'multipart required'})
            return
        # query 解析提前到读 body 之前（MINOR unhandled-valueerror）：畸形
        # w/h 直接干净 400，不读不解析 body；泳道开关供缓存键用。
        import urllib.parse
        try:
            w, h, emb_ocr, emb_vis = _parse_query(
                urllib.parse.urlparse(self.path).query)
        except ValueError:
            self._send(400, {'ok': False, 'error': 'bad query: w/h must be int'})
            return
        try:
            n = int(self.headers.get('Content-Length', 0) or 0)
        except (TypeError, ValueError):
            self._send(400, {'ok': False, 'error': 'bad Content-Length'})
            return
        if body_too_large(n):
            # 体积上限 32MB（MINOR no-body-cap，face svc 同款）：超大 body
            # 不读入内存直接 413；body 未消费 → 连接按关闭处理（上面置位）。
            self._send(413, {'ok': False, 'error': 'body too large'})
            return
        body = self.rfile.read(n) if n > 0 else b''
        if n <= 0 or len(body) == n:
            self.close_connection = False  # body 已消费干净，keep-alive 恢复
        if not body:
            self._send(400, {'ok': False, 'error': 'empty body'})
            return
        try:
            fields = parse_multipart(ct, body)
        except Exception as e:
            self._send(400, {'ok': False, 'error':
                             'parse multipart: ' + str(e)[:100]})
            return
        photo_id = fields.get('photo_id', b'').decode('utf-8', errors='replace')
        img = fields.get('image')
        if not img:
            self._send(400, {'ok': False, 'error': 'image field missing'})
            return
        # sha256 缓存键（2026-10-16）：字段缺失/空/非法 → 空串 → 不读不写缓存。
        sha_field = fields.get('sha256')
        sha256 = sha_field.decode('utf-8', errors='replace').strip().lower() \
            if sha_field else ''
        if not _valid_sha(sha256):
            sha256 = ''
        # OOM 修复：尽早释放原始 body 引用（fields 切片已独立），让
        # 多 MB 请求体在下游处理期间可被回收。
        body = None
        fields = None
        import gc
        gc.collect()
        # 泳道开关折进缓存键（防毒化，2026-11-07）：关泳道请求的存档
        # （vec=None）绝无可能被全量请求当 hit 命中；旧版无 lanes 前缀条目
        # 对新查询自然 miss。
        lanes = ('1' if emb_ocr else '0') + ('1' if emb_vis else '0')
        # 读路径：昂贵泳道（ThreadPoolExecutor.submit）之前先查缓存。
        # 命中直返（lookup 内已校验，任何故障 fail-open 返 None）。
        if sha256:
            _t_cache = time.time()
            cached = cache_store.lookup(sha256, OCR_VEC_DIM, VIS_VEC_DIM, lanes)
            if cached is not None:
                # 长图缓存自愈（2026-11-16 S2）：命中但 ocr.text 空且 aspect>2.0
                # → 视同 miss（旧缓存锁了坏结果），重算
                aspect = _compute_aspect(w, h)
                if _should_recompute_cached_tall_empty(cached, aspect):
                    print('[cache] tall-empty recompute: sha=%s aspect=%.2f text-empty'
                          % (sha256[:16], aspect), file=sys.stderr, flush=True)
                    # fall through to recompute
                else:
                    # 缓存存的是首次计算请求的 photo_id，回填本次请求的。
                    cached['photo_id'] = photo_id
                    cached['elapsed_ms'] = int((time.time() - _t_cache) * 1000)
                    self._send(200, cached, {'x-enrich-cache': 'hit'})
                    return

        t0 = time.time()
        partial = []
        ocr_out = vis_out = vis_slice_tags = None
        # 泳道墙钟死线（MINOR lane-deadline-missing）：三泳道并发共用同一
        # wall-clock 预算（从请求计算起点起算）；谁到点谁 raise 进 partial，
        # 单条死泳道（切片数×重试×退避）不再能拖穿 FC 函数超时。
        deadline = t0 + LANE_DEADLINE_S

        def lane_ocr():
            return call_ocr(img, w, h, emb_ocr, deadline)

        def lane_vis():
            return run_vis_lane(img, deadline)   # B4 T4：体上提模块级（纯委托）

        face_out = None
        with ThreadPoolExecutor(max_workers=3) as ex:
            f_ocr = ex.submit(lane_ocr) if emb_ocr else None
            f_vis = ex.submit(lane_vis) if emb_vis else None
            f_face = ex.submit(face_lane, img, deadline) if FACE_URL else None
            if f_ocr:
                try:
                    ocr_out = f_ocr.result()
                except Exception as e:
                    partial.append('ocr:' + str(e)[:80])
            if f_vis:
                try:
                    vis_out, vis_slice_tags = f_vis.result()
                except Exception as e:
                    partial.append('vis:' + str(e)[:80])
            if f_face:
                try:
                    face_out = f_face.result()
                except Exception as e:
                    partial.append('face:' + str(e)[:80])

        tags = top = main_tag = None
        if vis_out is not None:
            try:
                if vis_slice_tags is None:
                    tags, top, main_tag, _aerr = compute_tags(vis_out)   # 旧路径原样
                else:
                    tags = vis_slice.merge_tag_scores(vis_slice_tags, TAG_TOPK)
                    top = tags[0][0] if tags else None
                    v = vis_out / max(float(np.linalg.norm(vis_out)), 1e-12)
                    main_tag = int(np.argmax(ANCHORS @ v))               # 与 compute_tags 同式
            except Exception as e:
                partial.append('tags:' + str(e)[:60])

        resp = {
            'ok': True,
            'photo_id': photo_id,
            'tags': tags,
            'top': top,
            'main_tag': main_tag,
            'ocr': {k: v for k, v in (ocr_out or {}).items()
                    if k != 'ocr_vec'} or None,
            'ocr_vec': ocr_out.get('ocr_vec') if ocr_out else None,
            'visual_vec': (np.asarray(vis_out, dtype=np.float32).tolist()
                           if vis_out is not None else None),
            'faces': face_out.get('faces') if face_out else None,
            'partial': partial,
            'elapsed_ms': int((time.time() - t0) * 1000),
        }
        # 写路径：仅本次计算完整成功（ok 且无失败泳道）才 best-effort 写回；
        # partial 失败结果由 store() 拒绝入缓存（防毒化）。写失败只记日志，
        # 不影响响应。
        # 长图缓存自愈（2026-11-16 S2）：emb_ocr 开 + 结果 ocr.text 空 + aspect>2.0
        # → 跳过 store（防止坏结果再次锁缓存），下次 reenrich 重算
        if sha256:
            aspect_ws = _compute_aspect(w, h)
            if _should_skip_store_tall_empty(emb_ocr, resp, aspect_ws):
                print('[cache] tall-empty skip-store: sha=%s aspect=%.2f text-empty'
                      % (sha256[:16], aspect_ws), file=sys.stderr, flush=True)
            else:
                cache_store.store(sha256, resp, partial, lanes)
        self._send(200, resp, {'x-enrich-cache': 'miss'})

    def log_message(self, fmt, *args):
        pass


# ---------------- selftest（--selftest / ENRICH_SELFTEST=1；离线无网络无 OSS） ----------------

def _selftest():
    """离线契约自检（2026-11-07 MINOR 批扩容）：①缓存键泳道隔离+faces 形状门
    +TAG_TOPK 真值源（cache_store 走内存假传输）②凭证 fail-closed（monkeypatch
    模块常量，finally 还原）③multipart CRLF 锚定 ④窄瞬态重试（耗尽携带末次
    异常）+泳道墙钟 ⑤v4 编码 ASCII 回归锚；另 B4 T4 切片并行契约
    （乱序归位 D6/池帽双断言/全局帽/首异常/死线预检/单切片短路）。
    全程零 socket、零外部调用；
    assert 全过打印 PASS 计数，任一失败抛 AssertionError。"""
    global ENRICH_TOKEN, OCR_TOKEN, TONGYI_KEY, _post_bytes, \
        tongyi_image, VIS_SEM
    import hashlib as _hl

    n = 0

    def ok(cond, label):
        nonlocal n
        assert cond, 'selftest FAIL: ' + label
        n += 1

    # OSS env 仅供 _resolve_config（每调用读 env）；假传输兜住全部请求。
    saved_env = {k: os.environ.get(k) for k in (
        'OSS_BUCKET', 'OSS_ENDPOINT', 'ALIBABA_CLOUD_ACCESS_KEY_ID',
        'ALIBABA_CLOUD_ACCESS_KEY_SECRET')}
    os.environ.update(
        OSS_BUCKET='selftest-bucket',
        OSS_ENDPOINT='oss-cn-selftest-1.aliyuncs.com',
        ALIBABA_CLOUD_ACCESS_KEY_ID='STSELFTESTAKID',
        ALIBABA_CLOUD_ACCESS_KEY_SECRET='STSELFTESTSK')
    objects = {}

    def fake_transport(request, timeout):
        """内存对象存储：键=URL path；GET 未命中抛 RuntimeError(.status=404)
        （同真实传输的「404 干净 miss」契约）；PUT/GET 均带 md5 ETag。"""
        key = request.full_url.split('/', 3)[3]
        if request.get_method() == 'PUT':
            objects[key] = request.data
            return 200, {'etag': '"%s"' % _hl.md5(request.data).hexdigest()}, b''
        data = objects.get(key)
        if data is None:
            e = RuntimeError('status=404 body=<selftest miss>')
            e.status = 404
            raise e
        return 200, {'etag': '"%s"' % _hl.md5(data).hexdigest()}, data

    cache_store._set_transport(fake_transport)
    try:
        mv = cache_store.CACHE_MV
        dims = (OCR_VEC_DIM, VIS_VEC_DIM)

        def resp_of(visual_vec, photo_id='p-selftest'):
            return {'ok': True, 'photo_id': photo_id, 'tags': None, 'top': None,
                    'main_tag': None, 'ocr': None,
                    'ocr_vec': [0.0] * OCR_VEC_DIM,
                    'visual_vec': visual_vec, 'faces': None, 'partial': [],
                    'elapsed_ms': 0}

        # —— 泳道键隔离 ——
        ok(cache_store._key('a' * 64, '11') == f'{mv}/11/' + 'a' * 64 + '.json',
           'key folds lane flags')
        try:
            cache_store.lookup('b' * 64, OCR_VEC_DIM, VIS_VEC_DIM)
            missing = False
        except TypeError:
            missing = True
        ok(missing, 'lookup requires lanes (no silent default)')
        try:
            cache_store.store('b' * 64, resp_of(None))
            missing = False
        except TypeError:
            missing = True
        ok(missing, 'store requires lanes (no silent default)')

        sha = 'b' * 64
        cache_store.store(sha, resp_of([0.0] * VIS_VEC_DIM), [], '11')
        ok(f'{mv}/11/{sha}.json' in objects, 'full store lands in lanes=11 key')
        hit = cache_store.lookup(sha, *dims, '11')
        ok(isinstance(hit, dict) and hit.get('photo_id') == 'p-selftest',
           'full lookup hits own lanes')
        for lanes in ('01', '10', '00'):
            ok(cache_store.lookup(sha, *dims, lanes) is None,
               f'other-lanes lookup misses full entry ({lanes})')
        cache_store.store(sha, resp_of(None), [], '01')
        hit01 = cache_store.lookup(sha, *dims, '01')
        ok(hit01 is not None and hit01.get('visual_vec') is None,
           'lane-off store serves lane-off lookup')
        rehit = cache_store.lookup(sha, *dims, '11')
        ok(rehit is not None and rehit.get('visual_vec') is not None,
           'full entry intact alongside lane-off entry')
        # 旧格式条目（无 lanes 前缀）：对新查询必须 miss（孤儿不读取不碰撞）
        sha_old = 'c' * 64
        objects[f'{mv}/{sha_old}.json'] = json.dumps(
            resp_of([0.0] * VIS_VEC_DIM, photo_id='p-OLD')).encode('utf-8')
        ok(cache_store.lookup(sha_old, *dims, '11') is None,
           'legacy no-lanes entry misses new lookup')
        ok(f'{mv}/{sha_old}.json' in objects, 'legacy entry left untouched')

        # —— 凭证 fail-closed ——
        saved = (ENRICH_TOKEN, OCR_TOKEN, TONGYI_KEY)
        try:
            ENRICH_TOKEN = ''
            ok(_auth_gate({}) == (503, {'ok': False,
                                        'error': 'auth not configured'}),
               'empty ENRICH_TOKEN: no header -> 503 auth not configured')
            ok(_auth_gate({'Authorization': 'Bearer anything'})[0] == 503,
               'empty ENRICH_TOKEN: any bearer -> 503 (never open)')
            ENRICH_TOKEN = 'st-token'
            ok(_auth_gate({}) == (401, {'ok': False, 'error': 'unauthorized'}),
               'configured token: missing header -> 401')
            ok(_auth_gate({'Authorization': 'Bearer st-token'}) == (0, None),
               'configured token: correct bearer passes')
            ok(_auth_gate({'Authorization': 'Bearer wrong'})[0] == 401,
               'configured token: wrong bearer -> 401')
            OCR_TOKEN = ''
            try:
                call_ocr(b'x', 0, 0)
                raised = None
            except RuntimeError as e:
                raised = str(e)
            ok(raised is not None and 'OCR_TOKEN env missing' in raised,
               'empty OCR_TOKEN: OCR lane raises -> partial path (no crash)')
            TONGYI_KEY = ''
            try:
                tongyi_image(b'x')
                raised = None
            except RuntimeError as e:
                raised = str(e)
            ok(raised is not None and 'TONGYI_KEY env missing' in raised,
               'empty TONGYI_KEY: vis lane raises -> partial path (no crash)')
        finally:
            ENRICH_TOKEN, OCR_TOKEN, TONGYI_KEY = saved

        # —— 畸形输入 → 干净 400 的纯函数面（MINOR unhandled-valueerror）——
        ok(_parse_query('w=3&h=4') == (3, 4, True, True), 'parse_query valid')
        ok(_parse_query('') == (0, 0, True, True), 'parse_query defaults')
        try:
            _parse_query('w=abc&h=4')
            raised = False
        except ValueError:
            raised = True
        ok(raised, 'parse_query malformed w -> ValueError (handler -> 400)')

        # —— body 上限 / socket 超时（face svc 同款契约）——
        ok(MAX_BODY_BYTES == 32 * 1024 * 1024, 'MAX_BODY_BYTES = 32MB')
        ok(not body_too_large(MAX_BODY_BYTES), 'body cap: at-limit passes')
        ok(body_too_large(MAX_BODY_BYTES + 1), 'body cap: over-limit -> 413')
        ok(Handler.timeout == 60, 'Handler.timeout = 60')

        # —— multipart CRLF 锚定切分（MINOR naive-split）——
        bnd = 'STBOUNDARYX'
        ct = 'multipart/form-data; boundary=' + bnd
        img = b'\xff\xd8JPEGDATA--' + bnd.encode() + b'-NO-CRLF-ANCHOR\xff\xd9'
        body_mp = (
            '--{0}\r\nContent-Disposition: form-data; name="photo_id"\r\n\r\np1\r\n'
            '--{0}\r\nContent-Disposition: form-data; name="sha256"\r\n\r\n{1}\r\n'
            '--{0}\r\nContent-Disposition: form-data; name="image"; filename="i.jpg"'
            '\r\n\r\n'.format(bnd, 'a' * 64).encode()) + img \
            + '\r\n--{0}--\r\n'.format(bnd).encode()
        fields = parse_multipart(ct, body_mp)
        ok(fields.get('photo_id') == b'p1' and fields.get('sha256') == b'a' * 64,
           'multipart canonical fields parsed')
        ok(fields.get('image') == img,
           'multipart: bare boundary bytes inside payload do NOT split (CRLF anchor)')
        try:
            parse_multipart('multipart/form-data', body_mp)
            raised = False
        except ValueError:
            raised = True
        ok(raised, 'multipart missing boundary -> ValueError')

        # —— 窄瞬态重试 + 泳道墙钟（耗尽携带末次异常 / 到期先于网络）——
        import io as _io

        def _http_error(code, body=b'x'):
            return urllib.error.HTTPError('http://st', code, 'e', {},
                                          _io.BytesIO(body))

        saved_sleep = time.sleep
        saved_open = urllib.request.urlopen
        try:
            time.sleep = lambda s: None
            calls = {'n': 0}

            def flaky():
                calls['n'] += 1
                if calls['n'] == 1:
                    raise _http_error(429)
                return 'ok'
            ok(_retry_call(flaky, 'st') == 'ok' and calls['n'] == 2,
               'retry: transient 429 retried once then success')

            calls['n'] = 0

            def hard400():
                calls['n'] += 1
                raise _http_error(400, b'plain bad request')
            try:
                _retry_call(hard400, 'st')
                attempts_before_raise = None
            except urllib.error.HTTPError:
                attempts_before_raise = calls['n']
            ok(attempts_before_raise == 1,
               'retry: non-transient 400 raises immediately (1 attempt)')

            calls['n'] = 0

            def always429():
                calls['n'] += 1
                raise _http_error(429)
            try:
                _retry_call(always429, 'st')
                exhausted = None
            except RuntimeError as e:
                exhausted = e
            ok(exhausted is not None and 'retries exhausted' in str(exhausted)
               and getattr(exhausted.__cause__, 'code', None) == 429
               and calls['n'] == 4,
               'retry exhausted: carries LAST exception (chained) + 4 attempts')

            calls['n'] = 0

            def sig400():
                calls['n'] += 1
                if calls['n'] == 1:
                    raise _http_error(400, b'get feature error: DynamicCache')
                return 'ok'
            ok(_retry_call(sig400, 'st') == 'ok' and calls['n'] == 2,
               'retry: transient-400 signature (get feature error) retried')

            calls['n'] = 0

            def counter_fn():
                calls['n'] += 1
                raise _http_error(429)
            try:
                _retry_call(counter_fn, 'st', deadline=time.time() - 1)
                dead = None
            except RuntimeError as e:
                dead = e
            ok(dead is not None and 'lane deadline exceeded' in str(dead)
               and calls['n'] == 0,
               'lane deadline in past -> RuntimeError before first attempt')

            # —— tongyi_image 泳道墙钟（端到端：绝不到网络）——
            def _boom(*a, **k):
                raise AssertionError('urlopen must not be called on expired deadline')
            urllib.request.urlopen = _boom
            saved_key = TONGYI_KEY
            TONGYI_KEY = 'st-key'
            try:
                tongyi_image(b'x', deadline=time.time() - 1)
                tdead = None
            except RuntimeError as e:
                tdead = e
            ok(tdead is not None and 'lane deadline exceeded' in str(tdead),
               'tongyi_image: expired deadline raises pre-network')
            TONGYI_KEY = saved_key
        finally:
            time.sleep = saved_sleep
            urllib.request.urlopen = saved_open

        # —— faces 载荷形状门（MINOR faces-blind-replay；fix-r1 纠 bbox 形状
        # 为 face_pipeline.py 真实契约：4 元素数值 list 原样透传，非 dict）——
        def face_of(**over):
            f = {'bbox': [1.0, 2.0, 3.0, 4.0],
                 'score': 0.9, 'vec': [0.0] * cache_store.FACE_VEC_DIM,
                 'crop': 'b64string', 'eye_ratio': 0.3, 'energy': 12345.0}
            f.update(over)
            return f

        ok(cache_store._faces_ok([face_of()]), 'faces: canonical payload passes')
        bad_faces = {
            'foreign key': face_of(temp_path='/tmp/x.jpg'),
            'bbox wrong len': face_of(bbox=[1.0, 2.0, 3.0]),
            'bbox non-numeric': face_of(bbox=[1.0, 'x', 3.0, 4.0]),
            'bbox dict (stale contract)': face_of(
                bbox={'x1': 1.0, 'y1': 2.0, 'x2': 3.0, 'y2': 4.0}),
            'vec wrong dim': face_of(vec=[0.0] * 8),
            'crop not str': face_of(crop=123),
            'crop oversize': face_of(crop='x' * (cache_store._CROP_MAX_CHARS + 1)),
            'not a dict': 'poison',
            'score wrong type': face_of(score='high'),
        }
        for label, payload in bad_faces.items():
            ok(not cache_store._faces_ok([payload]), 'faces rejected: ' + label)
        ok(cache_store._schema_ok(
            {'ok': True, 'photo_id': 'p', 'ocr_vec': None, 'visual_vec': None,
             'partial': [], 'faces': [face_of(temp_path='/tmp/x')]},
            OCR_VEC_DIM, VIS_VEC_DIM) == 'faces malformed',
           'schema gate: poisoned faces -> entry invalid')
        # 真形状（list bbox）条目 store→lookup 必须命中——含人脸照片缓存不再
        # 存进即永久 miss（fix-r1 核心断言）。
        faces_entry = {'ok': True, 'photo_id': 'p', 'tags': None, 'top': None,
                       'main_tag': None, 'ocr': None,
                       'ocr_vec': [0.0] * OCR_VEC_DIM,
                       'visual_vec': [0.0] * VIS_VEC_DIM,
                       'faces': [face_of()], 'partial': [], 'elapsed_ms': 0}
        sha_p = 'd' * 64
        cache_store.store(sha_p, faces_entry, [], '11')
        hit_p = cache_store.lookup(sha_p, OCR_VEC_DIM, VIS_VEC_DIM, '11')
        hit_face = (hit_p or {}).get('faces') or [{}]
        ok(isinstance(hit_p, dict)
           and hit_face[0].get('crop') == 'b64string'
           and hit_face[0].get('bbox') == [1.0, 2.0, 3.0, 4.0],
           'real-shape faces entry: store->lookup hit, bbox list intact')
        poisoned_entry = dict(faces_entry, faces=[face_of(temp_path='/tmp/x.jpg')])
        sha_q = 'e' * 64
        cache_store.store(sha_q, poisoned_entry, [], '11')
        ok(cache_store.lookup(sha_q, OCR_VEC_DIM, VIS_VEC_DIM, '11') is None,
           'poisoned faces entry: stored bytes exist but lookup refuses (recompute)')

        # —— V4 编码非 ASCII（MINOR v4-encode-nonascii-latent）——
        key = 'v3/11/' + 'a' * 64 + '.json'
        legacy = ''
        for ch in key:   # 旧算法逐字复刻：ASCII 域必须逐字节一致（回归锚）
            if ('A' <= ch <= 'Z') or ('a' <= ch <= 'z') or ('0' <= ch <= '9') \
                    or ch in ('_', '-', '~', '.') or ch == '/':
                legacy += ch
            else:
                legacy += '%{0:02X}'.format(ord(ch))
        ok(cache_store._v4_encode(key, True) == legacy,
           'v4 encode: ASCII keys byte-identical to legacy algorithm')
        ok(cache_store._v4_encode('中', False) == '%E4%B8%AD',
           'v4 encode: non-ASCII -> UTF-8 byte percent-encoding (no >FF codes)')
        ok(cache_store._v4_encode('a/b', True) == 'a/b'
           and cache_store._v4_encode('a/b', False) == 'a%2Fb',
           'v4 encode: keep_slash semantics unchanged')

        # —— TAG_TOPK 单一真值源（MINOR tag-topk-coupling；reload 需重挂假传输）——
        saved_topk = os.environ.get('TAG_TOPK')
        try:
            os.environ['TAG_TOPK'] = '20'
            import importlib
            importlib.reload(cache_store)
            cache_store._set_transport(fake_transport)
            ok(cache_store._MAX_TAGS == 20, 'TAG_TOPK env feeds cache schema bound')
            ok(cache_store._tags_ok([['t%d' % i, 0.5] for i in range(20)]),
               'schema accepts TAG_TOPK-sized tags (env>15 no longer poisons cache)')
        finally:
            if saved_topk is None:
                os.environ.pop('TAG_TOPK', None)
            else:
                os.environ['TAG_TOPK'] = saved_topk
            importlib.reload(cache_store)
            cache_store._set_transport(fake_transport)
        ok(cache_store._MAX_TAGS == 15, 'default TAG_TOPK=15 after env restore')

        # —— B4 T3 契约 J：call_ocr 对 blocks 的 additive 透传（新/旧 OCR FC 双版）——
        saved_post = _post_bytes
        saved_ocr_tok = OCR_TOKEN
        try:
            OCR_TOKEN = 'st-token'

            def fake_ocr_resp(**over):
                d = {'ok': True, 'text': '行一\n行二', 'n_blocks': 2,
                     'mean_score': 0.9, 'density': 0.5,
                     'vec': [0.0] * OCR_VEC_DIM}
                d.update(over)
                return d

            t3_blocks = [
                {'text': '行一', 'score': 0.95,
                 'pts': [[1.0, 2.0], [3.0, 2.0], [3.0, 4.0], [1.0, 4.0]]},
                {'text': '行二', 'score': 0.88,
                 'pts': [[1.0, 10.0], [3.0, 10.0], [3.0, 12.0], [1.0, 12.0]]}]
            _post_bytes = lambda *a, **k: fake_ocr_resp(blocks=t3_blocks)
            t3_out = call_ocr(b'x', 4, 4)
            ok(t3_out.get('blocks') == t3_blocks,
               'T3-J: OCR FC new version blocks pass through call_ocr as-is')
            _post_bytes = lambda *a, **k: fake_ocr_resp()   # 旧版：无该键
            t3_out_old = call_ocr(b'x', 4, 4)
            ok(t3_out_old.get('blocks') is None
               and t3_out_old.get('text') == '行一\n行二',
               'T3-J: old OCR FC (no key) -> ocr.blocks is None, no crash')
        finally:
            _post_bytes = saved_post
            OCR_TOKEN = saved_ocr_tok

        # —— B4 T3 契约 K（本任务核心断言）：含 blocks 的 ocr 过缓存
        #    store→lookup 原样回放（实证 _schema_ok 不拒 additive ocr 键——
        #    §1.1 静读结论的运行时铁证）——
        t3_sha = 'f' * 64
        t3_entry = resp_of([0.0] * VIS_VEC_DIM)
        t3_ocr = {'text': '行一\n行二', 'n_blocks': 2, 'mean_score': 0.9,
                  'density': 0.5,
                  'blocks': [{'text': '行一', 'score': 0.95,
                              'pts': [[0.0, 0.0], [1.0, 0.0],
                                      [1.0, 1.0], [0.0, 1.0]]},
                             {'text': '行二', 'score': 0.88,
                              'pts': [[0.0, 2.0], [1.0, 2.0],
                                      [1.0, 3.0], [0.0, 3.0]]}]}
        t3_entry['ocr'] = t3_ocr
        cache_store.store(t3_sha, t3_entry, [], '11')
        t3_hit = cache_store.lookup(t3_sha, *dims, '11')
        ok(isinstance(t3_hit, dict)
           and t3_hit.get('ocr', {}).get('blocks') == t3_ocr['blocks']
           and t3_hit.get('ocr', {}).get('text') == '行一\n行二',
           'T3-K: entry with additive ocr.blocks stores+lookups, blocks intact')

        # —— B4 T3 契约 L（形状回声断言，如实定性）：do_POST 内联理解式
        #    「只滤 ocr_vec」复刻——含 blocks 的 ocr_out 过滤后 ocr 字典含
        #    blocks 且无 ocr_vec 键。该 comprehension 内联在 do_POST，selftest
        #    只能测副本测不到真行（真行过滤条件日后漂移时本契约仍绿=漂移盲区）；
        #    活路径证明=部署后探针步骤 3/4（响应含 blocks），本契约仅作单元级
        #    回归锚（计划 §四 T3 已如实记录）。
        t3_ocr_out = dict(t3_ocr, ocr_vec=[0.0] * OCR_VEC_DIM)
        t3_echo = {k: v for k, v in (t3_ocr_out or {}).items()
                   if k != 'ocr_vec'} or None
        ok(isinstance(t3_echo, dict) and 'blocks' in t3_echo
           and 'ocr_vec' not in t3_echo
           and t3_echo['blocks'] == t3_ocr['blocks'],
           'T3-L (shape echo): ocr dict keeps blocks, drops ocr_vec')

        # —— B4 T4 契约 M-R：切片并行（请求内小池 × 全局帽；D6 顺序确定性）——
        saved_t4 = (tongyi_image, VIS_SEM, urllib.request.urlopen,
                    vis_slice.crop_slices)
        try:
            # 契约 M（顺序确定性，D6 铁证）：4 片乱序完成（片0最慢）→
            # vecs 按切片序归位；均值与手工按序均值 np.array_equal 逐位一致。
            t4_slices = [bytes([65 + i]) * 3 for i in range(4)]  # AAA BBB CCC DDD
            t4_delay = {s: (3 - i) * 0.02 for i, s in enumerate(t4_slices)}

            def t4_fake_m(b, timeout=None, deadline=None):
                time.sleep(t4_delay[b])
                return np.full(4, float(t4_slices.index(b)), dtype=np.float32)

            tongyi_image = t4_fake_m
            t4_vecs = embed_slices(t4_slices, None, 3)
            ok([v[0] for v in t4_vecs] == [0.0, 1.0, 2.0, 3.0],
               'T4-M: out-of-order completion -> vecs restored to slice order')
            t4_manual = np.mean(np.stack(
                [np.full(4, float(i), dtype=np.float32)
                 for i in range(4)]), axis=0)
            ok(np.array_equal(np.mean(np.stack(t4_vecs), axis=0), t4_manual),
               'T4-M: parallel mean bitwise-equal to in-order mean (D6)')

            # 契约 N（池上限，双断言 F6）：前 3 个调用在 latch 会合强制重叠
            # （下界=重叠确实发生，非时序运气）；锁保护计数器峰值≤池帽
            # （上界=池帽须计数器证明）。
            t4_latch = threading.Event()
            t4_lock = threading.Lock()
            t4_cur, t4_peak, t4_seen = [0], [0], [0]

            def t4_fake_n(b, timeout=None, deadline=None):
                with t4_lock:
                    t4_cur[0] += 1
                    t4_peak[0] = max(t4_peak[0], t4_cur[0])
                    t4_seen[0] += 1
                    if t4_seen[0] == 3:
                        t4_latch.set()       # 第 3 个到达才放行 → 强制重叠
                t4_latch.wait(5)
                with t4_lock:
                    t4_cur[0] -= 1
                return np.zeros(4, dtype=np.float32)

            tongyi_image = t4_fake_n
            embed_slices(t4_slices, None, 3)
            ok(t4_peak[0] >= 2,
               'T4-N lower: workers genuinely overlapped (latch-forced)')
            ok(t4_peak[0] <= 3,
               'T4-N upper: peak concurrency bounded by pool cap (counter)')

            # 契约 O（全局帽）：VIS_SEM 换 1 许可 → 两个 embed_slices 并发跑
            # → 假 embed 内计数器峰值 ≤1（全局帽跨请求复用实证）。
            VIS_SEM = threading.Semaphore(1)
            t4_lock2 = threading.Lock()
            t4_cur2, t4_peak2 = [0], [0]

            def t4_fake_o(b, timeout=None, deadline=None):
                with t4_lock2:
                    t4_cur2[0] += 1
                    t4_peak2[0] = max(t4_peak2[0], t4_cur2[0])
                time.sleep(0.01)
                with t4_lock2:
                    t4_cur2[0] -= 1
                return np.zeros(4, dtype=np.float32)

            tongyi_image = t4_fake_o
            with ThreadPoolExecutor(max_workers=2) as t4_ex:
                t4_fa = t4_ex.submit(embed_slices, t4_slices, None, 3)
                t4_fb = t4_ex.submit(embed_slices, t4_slices, None, 3)
                t4_fa.result()
                t4_fb.result()
            ok(t4_peak2[0] <= 1,
               'T4-O: global VIS_SEM(1) caps concurrency across two requests')

            # 契约 P（失败契约）：片 2 抛 RuntimeError → embed_slices 原样
            # 上抛同异常（首异常传播，部分成功结果不上浮）。
            def t4_fake_p(b, timeout=None, deadline=None):
                if t4_slices.index(b) == 1:
                    raise RuntimeError('slice-2 boom')
                return np.zeros(4, dtype=np.float32)

            tongyi_image = t4_fake_p
            try:
                embed_slices(t4_slices, None, 3)
                t4_p_err = None
            except RuntimeError as e:
                t4_p_err = e
            ok(t4_p_err is not None and 'slice-2 boom' in str(t4_p_err),
               'T4-P: first slice exception propagates, no partial surface')

            # 契约 Q（死线）：deadline 已过 → 提交前逐片 _dead 抛
            # lane deadline exceeded，urlopen 恒不被触（:853-864 同款 idiom）。
            def t4_boom_open(*a, **k):
                raise AssertionError(
                    'urlopen must not be called on expired deadline')

            urllib.request.urlopen = t4_boom_open
            try:
                embed_slices(t4_slices, time.time() - 1, 3)
                t4_q_err = None
            except RuntimeError as e:
                t4_q_err = e
            ok(t4_q_err is not None
               and 'lane deadline exceeded' in str(t4_q_err),
               'T4-Q: expired deadline raises pre-submit, urlopen untouched')

            # 契约 R（单切片短路）：K==1 → 假 embed 恰 1 次、入参==原切片
            # 字节、返回 (vec, None)（≤2:1 字节等价锚路径行为不变）。
            # crop_slices 走合成单切片（计划既定 monkeypatch idiom，免真图）。
            vis_slice.crop_slices = lambda b, max_aspect=2.0: [b]
            t4_r_calls = []

            def t4_fake_r(b, timeout=None, deadline=None):
                t4_r_calls.append(b)
                return np.full(4, 7.0, dtype=np.float32)

            tongyi_image = t4_fake_r
            t4_r_vec, t4_r_tags = run_vis_lane(b'SINGLE', None)
            ok(len(t4_r_calls) == 1 and t4_r_calls[0] == b'SINGLE'
               and t4_r_tags is None and float(t4_r_vec[0]) == 7.0,
               'T4-R: K==1 short-circuit -> one call, original bytes, (vec,None)')
        finally:
            tongyi_image, VIS_SEM = saved_t4[0], saved_t4[1]
            urllib.request.urlopen = saved_t4[2]
            vis_slice.crop_slices = saved_t4[3]
    finally:
        cache_store._set_transport(None)
        for k, v in saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
    # S2 selftest: 长图缓存自愈纯函数
    # _compute_aspect
    ok(_compute_aspect(0, 100) == 1.0, 'S2: aspect w=0 -> 1.0')
    ok(_compute_aspect(100, 0) == 1.0, 'S2: aspect h=0 -> 1.0')
    ok(_compute_aspect(-10, 100) == 1.0, 'S2: aspect w<0 -> 1.0')
    ok(abs(_compute_aspect(100, 200) - 2.0) < 1e-6, 'S2: aspect 100x200 = 2.0')
    ok(abs(_compute_aspect(200, 100) - 2.0) < 1e-6, 'S2: aspect 200x100 = 2.0')
    ok(abs(_compute_aspect(100, 600) - 6.0) < 1e-6, 'S2: aspect 100x600 = 6.0')
    ok(abs(_compute_aspect(100, 100) - 1.0) < 1e-6, 'S2: aspect 100x100 = 1.0')

    # _should_recompute_cached_tall_empty
    cached_empty = {'ocr': {'text': ''}}
    cached_none = {'ocr': {'text': None}}
    cached_no_ocr = {'ocr': None}
    cached_text = {'ocr': {'text': 'hello'}}

    ok(_should_recompute_cached_tall_empty(cached_empty, 1.5) is False,
       'S2: recompute aspect<=2.0 -> False')
    ok(_should_recompute_cached_tall_empty(cached_empty, 3.0) is True,
       'S2: recompute aspect>2.0 + text empty -> True')
    ok(_should_recompute_cached_tall_empty(cached_none, 3.0) is True,
       'S2: recompute aspect>2.0 + text None -> True')
    ok(_should_recompute_cached_tall_empty(cached_no_ocr, 3.0) is True,
       'S2: recompute aspect>2.0 + ocr None -> True')
    ok(_should_recompute_cached_tall_empty(cached_text, 3.0) is False,
       'S2: recompute aspect>2.0 + text present -> False')

    # _should_skip_store_tall_empty
    resp_empty = {'ocr': {'text': ''}}
    resp_none = {'ocr': {'text': None}}
    resp_no_ocr = {'ocr': None}
    resp_text = {'ocr': {'text': 'hello'}}

    ok(_should_skip_store_tall_empty(False, resp_empty, 3.0) is False,
       'S2: skip emb_ocr off -> False')
    ok(_should_skip_store_tall_empty(True, resp_empty, 1.5) is False,
       'S2: skip aspect<=2.0 -> False')
    ok(_should_skip_store_tall_empty(True, resp_empty, 3.0) is True,
       'S2: skip aspect>2.0 + text empty -> True')
    ok(_should_skip_store_tall_empty(True, resp_none, 3.0) is True,
       'S2: skip aspect>2.0 + text None -> True')
    ok(_should_skip_store_tall_empty(True, resp_no_ocr, 3.0) is True,
       'S2: skip aspect>2.0 + ocr None -> True')
    ok(_should_skip_store_tall_empty(True, resp_text, 3.0) is False,
       'S2: skip aspect>2.0 + text present -> False')

    print(f'[selftest] {n} assertions PASS', flush=True)


if __name__ == '__main__':
    if '--selftest' in sys.argv or os.environ.get('ENRICH_SELFTEST') == '1':
        _selftest()
    else:
        print(f'[album-enrich-fc] tongyi={TONGYI_MODEL} conc={WEMM_MAX_CONC} '
              f'timeout={LANE_TIMEOUT_S}s', flush=True)
        srv = ThreadingHTTPServer(('0.0.0.0', PORT), Handler)
        print(f'[album-enrich-fc] listening on {PORT}', flush=True)
        srv.serve_forever()
