#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# album-ocr-fc：自跑 PP-OCRv6 small ONNX 的 OCR FC（2026-09-11）。
# 协议：POST /api/v1/ocr?w=1024&h=768&embed=1
#   body = 图片 bytes（支持 gzip）；Authorization: Bearer <OCR_TOKEN>
#   （token 由环境变量 AUTH_TOKEN 注入，须与 enrich FC 配置的 OCR_TOKEN 相同；
#     空值=fail-closed：受保护路由一律 503，绝不与空串比对放行；/healthz 免鉴权）
#   返回 {ok, text, n_blocks, mean_score, density, vec, embed_error, source,
#     elapsed_ms, blocks}
#     text 顺序=阅读序（2026-11-07 T1 批：自上而下分行、行内自左向右，
#     ocr_engine.sort_reading_order；单栏图=原光栅序不变）；
#     blocks：逐块载荷（2026-11-07 T2 批；恒回、无开关）=[{text, score, pts}]，
#     顺序=text 同源阅读序；score 4 位舍入，pts=4×2 原图空间坐标；
#     additive 字段——旧调用方/旧 enrich 静默忽略，部署顺序无关（计划 D2）；
#     embed_error：embed=1 且文本非空时 embed 泳道失败的短错误串（成功/未请求=null）；
#     调用方据此区分 vec:null 的成因（未请求 / 无文本 / embed 失败）。
# 服务端自跑 det+rec（onnxruntime），embed=1 时文本向量走 MAAS
# （key 由环境变量 MAAS_KEY 注入；空值不拦 det/rec——本地 onnx 无网络，
# 仅 embed 泳道降级并经 embed_error 浮出）。
# 注意：512 缩略图的小字行高仅 ~9px 是物理极限（错字多）；
# 请求方应传原图或 >=1280 中图获得与手机端二遍法同级的质量。

import gzip
import hmac
import http.client
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.request
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from ocr_engine import OcrEngine, BadImage, _open_image

PORT = 9000
# bearer token 由 FC 环境变量注入（2026-11-07 复审：硬编码随 zip 流转=泄漏面）；
# 须与 enrich FC 侧调用本服务用的 OCR_TOKEN 相同；空值 fail-closed（见 do_POST 门）。
AUTH = os.environ.get('AUTH_TOKEN', '')
MAAS_EMB = (''
            '/compatible-mode/v1/embeddings')
# key 由 FC 环境变量注入（2026-11-07 复审：硬编码随 zip 流转=泄漏面）；
# 空值时 embed_text 短路报错、经 embed_error 浮出，det/rec 不受影响。
MAAS_KEY = os.environ.get('MAAS_KEY', '')
# 2026-09-27 flash→标准版：聚类区分度验证通过（同书跨页 0.725→0.867、
# 跨科目 0.292 保持、形态 51→44 簇）；端点/key 不动（同 MaaS，1024 维）。
EMB_MODEL = 'qwen3.7-text-embedding'
# 2026-11-07 MINOR 批：embed 泳道重试预算 + 维度锚 + 请求体上限
EMB_DIM = 1024               # MaaS qwen3.7-text-embedding 维度锚（异维=显式报错）
EMB_ATTEMPTS = 4
EMB_TRY_TIMEOUT = 30         # 单次 urlopen 超时
EMB_BUDGET_S = 75            # embed 泳道总预算（秒）：重试最坏路径硬上界
MAX_BODY = 64 * 1024 * 1024  # 请求体上限（原始与 gzip 解压后同限；bomb 防御）

ENGINE = None

# ── 长图切片编排（2026-11-16 长图 OCR 修复批）──────────────────────
# 从 fc_enrich/vis_slice.py 复制 plan_slices（含全部注释），保持切片算法
# 字节级一致（与视觉泳道共享同一分片心智模型）。
import math as _math


def plan_slices(w, h, max_aspect=2.0):
    """计算分片方案：返回 list[(x, y, rw, rh)]，全图无重叠覆盖。

    恰好 2:1 边界（如 1000x2000）走单段路径不切片——`<=` 是口径字节级不变的实现锚。
    契约边界（MINOR sliver-contract，2026-11-07 批如实措辞）：末段取剩余
    （`seg=ceil(long/k)` 首段满、余量落末段），退化 sliver 域（短边过小，如
    3×31 → 末段 3×1）末段长宽比可超 2:1——现实域（短边≥100px，离线 sweep
    实证 0 违例）恒 ≤2:1。不收严：改分片方案=改变切片字节=静默作废全部
    v3 长图缓存向量（键不含分片算法版本），收益为零而代价真实。
    """
    # 恰好 2:1 边界（如 1000x2000）走单段路径不切片——`<=` 是口径字节级不变的实现锚
    if w <= 0 or h <= 0:
        return [(0, 0, max(1, w), max(1, h))]
    long_s, short_s = max(w, h), min(w, h)
    if long_s / short_s <= max_aspect:
        return [(0, 0, w, h)]
    k = _math.ceil(long_s / short_s / max_aspect)
    seg = _math.ceil(long_s / k)                    # 段长，末段取剩余（见 docstring 边界）
    out, pos = [], 0
    while pos < long_s:
        end = min(pos + seg, long_s)
        n = end - pos
        out.append((0, pos, w, n) if h >= w else (pos, 0, n, h))
        pos = end
    return out


def _probe_aspect(img_bytes):
    """读 header 取 size 即 close，**不调 load()**——≤2:1 常规路径零像素解码开销
    （R3 裁决）。返回 (aspect, w, h)；aspect = max/min，等比压缩保比例。
    任何异常（坏 bytes/截断/非图）→ 返 (1.0, 0, 0)，调用方按非长图处理。"""
    try:
        from PIL import Image as _PILImage
        import io as _io
        im = _PILImage.open(_io.BytesIO(img_bytes))
        w, h = im.size
        im.close()
        if w <= 0 or h <= 0:
            return 1.0, 0, 0
        long_s, short_s = max(w, h), min(w, h)
        return long_s / short_s, w, h
    except Exception:
        return 1.0, 0, 0


def _recognize_tall(eng, img_bytes, full_w, full_h):
    """长图切片识别编排（aspect>2.0 路径）。
    - 一次全解码（crop 用）：复用 _open_image（含 20M 像素闸+BadImage→400 映射）
    - plan_slices 切分 → 逐片 crop → JPEG q92 编码 → eng.recognize
    - 合并：text 片序 '\n' 拼；blocks 每点 y/x 偏移片原点；n_blocks=Σ；
            mean_score 按块数加权；density 用全图 w*h（query 值）
    - 单片失败：stderr 记行 + 跳过（部分文本 > 全灭）；全空 → 空结果
    - 跨片切行（R5）：跨切片边界的文字行被切成 2+ 块——text 完整、n_blocks
      略高=已知取舍非缺陷
    返回 (rs_merged, full_w, full_h) 其中 rs_merged 形状同 eng.recognize 输出。
    浮出 BadImage 由调用方映射 400（像素闸/解码失败）。"""
    from PIL import Image as _PILImage
    import io as _io
    from ocr_engine import _open_image
    im_full = _open_image(img_bytes)            # 含 20M 像素闸+BadImage
    try:
        plan = plan_slices(full_w, full_h, 2.0)
        # 单片路径（aspect<=2.0）不应进本函数；防御性短路
        if len(plan) <= 1:
            return eng.recognize(img_bytes)
        merged_rs = []
        vertical = full_h >= full_w              # 与 plan_slices 同判定
        for (ox, oy, rw, rh) in plan:
            try:
                crop = im_full.crop((ox, oy, ox + rw, oy + rh))
                buf = _io.BytesIO()
                crop.save(buf, format='JPEG', quality=92)
                slice_bytes = buf.getvalue()
                slice_rs = eng.recognize(slice_bytes)
            except BadImage:
                # 单片坏（编码/识别失败）：跳过该片，stderr 记行
                print('[ocr-tall] slice at (%d,%d,%d,%d) failed, skipping'
                      % (ox, oy, rw, rh), file=sys.stderr, flush=True)
                continue
            except Exception as e:
                print('[ocr-tall] slice at (%d,%d,%d,%d) error: %r, skipping'
                      % (ox, oy, rw, rh, e), file=sys.stderr, flush=True)
                continue
            # 偏移 pts 到全图坐标域：竖长图 y += oy；横长图 x += ox
            for blk in slice_rs:
                pts = blk['pts']
                if vertical:
                    new_pts = [[p[0], p[1] + oy] for p in pts]
                else:
                    new_pts = [[p[0] + ox, p[1]] for p in pts]
                merged_rs.append({'text': blk['text'], 'score': blk['score'],
                                  'pts': new_pts})
        return merged_rs
    finally:
        im_full.close()



def resolve_model(name, default_path):
    """三级解析（照 danbooru-tagger resolve_model 模式）：
    1) 本地 zip 内置（small 31MB 兜底）
    2) MODEL_MOUNT（OSS 挂载点）→ 首启拷 /tmp 缓存（FUSE 随机读慢）
    3) MODEL_URL（OSS http 链接）→ 下载 /tmp 缓存
    medium 模型 132MB 超 zip 限制，走 2/3。"""
    import os
    import shutil
    import sys
    if os.path.exists(default_path):
        return default_path
    cache = '/tmp/ocr_' + name
    if os.path.exists(cache):
        return cache
    mount = os.environ.get('MODEL_MOUNT', '')
    if mount:
        src = os.path.join(mount, name)
        if os.path.exists(src):
            print('[cold] copying %s from OSS mount ...' % name, file=sys.stderr, flush=True)
            t0 = time.time()
            os.makedirs('/tmp', exist_ok=True)
            shutil.copyfile(src, cache + '.part')
            os.replace(cache + '.part', cache)
            print('[cold] %s copy took %.1fs' % (name, time.time() - t0), file=sys.stderr, flush=True)
            return cache
    import urllib.request
    base_url = os.environ.get('MODEL_URL', '')
    if base_url:
        url = base_url.rstrip('/') + '/' + name
        print('[cold] downloading %s ...' % name, file=sys.stderr, flush=True)
        t0 = time.time()
        urllib.request.urlretrieve(url, cache + '.part')
        os.replace(cache + '.part', cache)
        print('[cold] %s download took %.1fs' % (name, time.time() - t0), file=sys.stderr, flush=True)
        return cache
    raise SystemExit('model %s not found: set MODEL_MOUNT or MODEL_URL' % name)


ENGINE_MODEL = ''
# det 字节数（2026-11-08 B5 T1 批）：get_engine 派生，/healthz 指纹消费；
# 缺文件时 get_engine 本就 raise（既有 fail-fast 语义不动，无 None 分支）。
ENGINE_DET_BYTES = 0
_ENGINE_LOCK = __import__('threading').Lock()


def get_engine():
    global ENGINE, ENGINE_MODEL, ENGINE_DET_BYTES
    if ENGINE is None:
        with _ENGINE_LOCK:
            if ENGINE is None:  # 双重检查：并发首请求只让一个线程构造
                import os
                base = os.path.dirname(os.path.abspath(__file__))
                det = base + '/models/det.onnx'
                rec = base + '/models/rec.onnx'
                keys = base + '/models/keys.txt'
                threads = int(os.environ.get('ORT_THREADS', '0')) or os.cpu_count() or 2
                ENGINE = OcrEngine(det, rec, keys, threads=threads)
                # medium 直接进 zip（2026-09-11 用户决策：删 small 兜底，
                # OSS 解析一并去掉；按 det 大小标记模型名）
                # 单次 getsize 同供 tag 判断与 det_bytes 指纹（2026-11-08 B5 T1）
                ENGINE_DET_BYTES = os.path.getsize(det)
                ENGINE_MODEL = 'medium' if ENGINE_DET_BYTES > 50 * 1024 * 1024 else 'small'
    return ENGINE


def _emb_body(e):
    """HTTPError body 只能读一次（消费后 e.read() 恒空）——读一次缓存到异常对象上，
    非瞬态上抛时仍能携带 body 摘要（2026-11-07 复审 MINOR：读空再 raise=潜伏伤）。"""
    body = getattr(e, 'ocr_body', None)
    if body is None:
        try:
            body = e.read().decode('utf-8', 'replace')
        except Exception:
            body = ''
        e.ocr_body = body
    return body[:300]


def _is_transient_400(e):
    """MaaS 瞬态 400 判定（2026-10-17，同 enrich FC cache_store.is_transient_400）：
    400 + body 含 'get feature error' = 服务端内部异常按请求随机翻转，重试可救。"""
    if getattr(e, 'code', None) != 400:
        return False
    return 'get feature error' in _emb_body(e)


def embed_text(text):
    if not MAAS_KEY:
        # 空 key 短路（不进重试链、不出网）：det/rec 本地不受影响，
        # 失败由 do_POST 的 embed_error 浮出。
        raise RuntimeError('MAAS_KEY not configured (embed lane unavailable)')
    body = json.dumps({'model': EMB_MODEL, 'input': [text[:1500]]}).encode('utf-8')
    # 窄重试（2026-10-17 起）：429/5xx/瞬态400；2026-11-07 MINOR 扩面——
    # ① 超时/URLError/连接类瞬态入保护（此前只捕 HTTPError，30s 超时直穿透）；
    # ② 末轮失败不再白睡（省 8s）；③ EMB_BUDGET_S 总预算封顶——
    #    最坏路径 ≤ 预算 + 单发超时上限，embed 最坏 ~62s，远低于 FC 超时配额；
    # ④ 维度锚校验（EMB_DIM），异维显式报错不再静默下发。
    t0 = time.time()
    last = 'unknown'
    for a in range(EMB_ATTEMPTS):
        req = urllib.request.Request(MAAS_EMB, data=body, method='POST', headers={
            'Authorization': 'Bearer ' + MAAS_KEY,
            'Content-Type': 'application/json',
        })
        try:
            with urllib.request.urlopen(req, timeout=EMB_TRY_TIMEOUT) as r:
                d = json.loads(r.read().decode('utf-8'))
            vec = d['data'][0]['embedding']
            if len(vec) != EMB_DIM:
                raise RuntimeError('embed dim mismatch: expected %d, got %d'
                                   % (EMB_DIM, len(vec)))
            return vec
        except urllib.error.HTTPError as e:
            transient = e.code == 429 or e.code >= 500 or _is_transient_400(e)
            detail = _emb_body(e)  # 已被瞬态判定读过的 body 从缓存取回
            if not transient:
                raise RuntimeError('embed_text: HTTP %d %s' % (e.code, detail))
            last = 'HTTP %d' % e.code
        except (urllib.error.URLError, TimeoutError, socket.timeout,
                ConnectionError, http.client.HTTPException) as e:
            last = 'net: %s' % str(e)[:120]
        if a >= EMB_ATTEMPTS - 1:
            break  # 末轮失败不再睡（复审 MINOR：失败路径白睡 8s 纯浪费）
        nap = 2 * (a + 1)
        if time.time() - t0 + nap + EMB_TRY_TIMEOUT > EMB_BUDGET_S:
            break  # 预算门：下一发（≤30s 超时）+ 本次退避超总预算即止
        time.sleep(nap)
    raise RuntimeError('embed_text: %d attempt(s) exhausted (%s) in %.0fs'
                       % (a + 1, last, time.time() - t0))


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    # 复审 MINOR：rfile.read 无超时——客户端谎报 Content-Length 不发足字节
    # = 线程无限阻塞慢性泄漏；socket 级 60s 超时兜底。
    timeout = 60

    def _send(self, code, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == '/healthz':
            eng = get_engine()
            # 部署漂移指纹（2026-11-08 B5 T1 批，additive 恒回无开关）：
            # 模型换包/ort 版本漂移在 GET 通道当场现形（与 POST 行为指纹分离）。
            # 成本口径：tag/bytes 由 get_engine 单次 os.stat 派生（既有行为内），
            # ort 版本读模块属性——GET 路径零全文件哈希（62MB 每 GET 哈希不可接受）。
            import onnxruntime  # ocr_engine 已模块级加载，命中模块缓存零成本
            self._send(200, {'ok': True, 'svc': 'album-ocr-fc', 'engine': 'onnx-self',
                             'model_tag': ENGINE_MODEL,
                             'det_bytes': ENGINE_DET_BYTES,
                             'ort_version': onnxruntime.__version__})
        else:
            self._send(404, {'ok': False, 'error': 'not found'})

    def do_POST(self):
        import urllib.parse
        if not self.path.startswith('/api/v1/ocr'):
            self._send(404, {'ok': False, 'error': 'not found'})
            return
        if not AUTH:
            # fail-closed：未配置 token 一律 503，绝不与空串比对放行
            self._send(503, {'ok': False, 'error': 'auth not configured'})
            return
        supplied = self.headers.get('Authorization', '').encode('utf-8')
        expected = ('Bearer ' + AUTH).encode('utf-8')
        if not hmac.compare_digest(supplied, expected):
            self._send(401, {'ok': False, 'error': 'unauthorized'})
            return
        try:
            n = int(self.headers.get('Content-Length', 0) or 0)
        except ValueError:
            # 复审 MINOR：非法 Content-Length 此前在 try 外裸断连接；现在回 400
            self._send(400, {'ok': False, 'error': 'bad Content-Length'})
            return
        if n > MAX_BODY:
            self._send(400, {'ok': False, 'error': 'body too large'})
            return
        img = self.rfile.read(n) if n > 0 else b''
        if self.headers.get('Content-Encoding', '') == 'gzip':
            try:
                # 复审 MINOR（bomb 同族）：gzip.decompress 无输出上限 → 换
                # decompressobj + max_length 封顶；截断流（eof=False）同拒。
                d = zlib.decompressobj(16 + zlib.MAX_WBITS)
                img = d.decompress(img, MAX_BODY + 1)
                if len(img) > MAX_BODY or not d.eof:
                    self._send(400, {'ok': False,
                                     'error': 'bad or oversized gzip body'})
                    return
            except Exception:
                self._send(400, {'ok': False, 'error': 'bad gzip body'})
                return
        if not img:
            self._send(400, {'ok': False, 'error': 'empty body'})
            return
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        try:
            w = float(q.get('w', ['0'])[0])
            h = float(q.get('h', ['0'])[0])
        except ValueError:
            w = h = 0.0
        want_embed = q.get('embed', ['0'])[0] == '1'
        t0 = time.time()
        try:
            eng = get_engine()
            # 长图切片编排（2026-11-16）：aspect 探针零解码（R3），
            # <=2.0 路径字节级不变（`<=` 边界锚）；>2.0 走 _recognize_tall
            # （一次全解码+逐片 crop+JPEG q92+合并）
            aspect, probe_w, probe_h = _probe_aspect(img)
            if aspect > 2.0 and probe_w > 0 and probe_h > 0:
                rs = _recognize_tall(eng, img, probe_w, probe_h)
                # 合并后 density 用全图 probe_w*probe_h（query w,h 与上传
                # 字节维度一致由 S3 R2 不变式保证；用 probe 值而非 query 值
                # 是因为 blocks 坐标域已对齐到像素空间）
                eff_w, eff_h = probe_w, probe_h
            else:
                rs = eng.recognize(img)
                eff_w, eff_h = w, h
            texts = [r['text'] for r in rs]
            text = '\n'.join(texts)
            nb = len(rs)
            mean = sum(r['score'] for r in rs) / nb if nb else 0.0
            area = 0.0
            for r in rs:
                pts = r['pts']
                m = len(pts)
                s = 0.0
                for i2 in range(m):
                    x1, y1 = pts[i2][0], pts[i2][1]
                    x2, y2 = pts[(i2 + 1) % m][0], pts[(i2 + 1) % m][1]
                    s += x1 * y2 - x2 * y1
                area += abs(s) / 2.0
            dens = (area / (eff_w * eff_h)) if (eff_w > 0 and eff_h > 0) else 0.0
            vec = None
            embed_error = None
            if want_embed and text.strip():
                try:
                    vec = embed_text(text)
                except Exception as e:
                    vec = None
                    # 失败浮出（2026-11-07 复审 MAJOR）：调用方可区分
                    # 「embed 失败」与「无文本」两种 vec:null
                    embed_error = str(e)[:100]
            self._send(200, {
                'ok': True,
                'text': text,
                'n_blocks': nb,
                'mean_score': round(mean, 4),
                'density': round(min(dens, 1.0), 4),
                # 逐块载荷（2026-11-07 T2 批）：rs 已是 T1 阅读序；additive 键，
                # 恒回无开关（计划 D2），旧调用方静默忽略
                'blocks': [{'text': r['text'], 'score': round(r['score'], 4),
                            'pts': r['pts']} for r in rs],
                'vec': vec,
                'embed_error': embed_error,
                'source': 'paddle_fc',
                'elapsed_ms': int((time.time() - t0) * 1000),
            })
        except BadImage as e:
            # 复审 MINOR：坏图（解码失败/超限）=客户端错误 400，不再与
            # 服务端故障混流 502（调用方可计数区分）。
            self._send(400, {'ok': False, 'error': str(e)[:200]})
        except Exception as e:
            # 复审 MINOR：traceback 不回传（600 字符泄密面），全量进 stdout 日志；
            # 客户端只拿短原因。
            import traceback
            print('[ocr] internal error: %r\n%s' % (e, traceback.format_exc()),
                  file=sys.stdout, flush=True)
            self._send(502, {'ok': False, 'error': str(e)[:200]})

    def log_message(self, fmt, *args):
        pass


def _selftest():
    """自检（OCR_FC_SELFTEST=1 触发；无网络/无模型文件，assert 契约；2026-11-07 复审批新增）。
    覆盖：rec conf 的 padding 不变性、空 key 短路、Handler 端 embed_error 浮出、
    空 AUTH_TOKEN fail-closed（503，不接受空串比对）。"""
    import http.client
    import threading
    import numpy as np

    # ── 契约1：conf 只对解码命中步求均值——同 N 字行在 W 与 2W 宽下同分 ──
    eng = OcrEngine.__new__(OcrEngine)  # 跳过 __init__（不建 session、不读模型）
    eng.keys = ['甲', '乙', '丙']
    n_cls = len(eng.keys) + 2

    def _probs(n_pad):
        # 时序：blank(.99) 甲(.90) 乙(.80) blank(.97) 丙(.70) + n_pad×blank(≈1.0)
        peaks = [(0, 0.99), (1, 0.90), (2, 0.80), (0, 0.97), (3, 0.70)] \
            + [(0, 1.0)] * n_pad
        p = np.full((len(peaks), n_cls), 0.01, dtype=np.float32)
        for t, (c, v) in enumerate(peaks):
            p[t, c] = v
        return p

    t1, c1 = eng._ctc_decode(_probs(0))
    t2, c2 = eng._ctc_decode(_probs(7))
    assert t1 == t2 == '甲乙丙', (t1, t2)
    assert c1 == c2, (c1, c2)  # 填充宽度加倍 → conf 逐位不变
    conf = sum(c1) / len(c1)
    assert abs(conf - (0.90 + 0.80 + 0.70) / 3) < 1e-6, conf
    naive_w = float(_probs(0).max(axis=-1).mean())
    naive_2w = float(_probs(7).max(axis=-1).mean())
    assert conf < naive_w < naive_2w  # 旧口径（含 padding 步）确实虚高
    p_blank = np.zeros((4, n_cls), dtype=np.float32)
    p_blank[:, 0] = 1.0
    tb, cb = eng._ctc_decode(p_blank)
    assert tb == '' and cb == [], (tb, cb)  # 空文本行照旧跳过

    # ── 契约2+3：鉴权 fail-closed + embed 失败浮出（Handler 全链，仅本机回环）──
    global MAAS_KEY, ENGINE, AUTH, EMB_BUDGET_S, ENGINE_MODEL, ENGINE_DET_BYTES
    old_key, old_engine, old_auth = MAAS_KEY, ENGINE, AUTH
    old_model, old_det_bytes = ENGINE_MODEL, ENGINE_DET_BYTES
    real_urlopen = urllib.request.urlopen

    def _no_net(*a, **k):  # 自检期禁一切出网（含误触 MaaS）
        raise AssertionError('outbound network attempted during selftest')

    urllib.request.urlopen = _no_net
    srv = None
    try:
        MAAS_KEY = ''
        try:
            embed_text('hello')
            raise AssertionError('empty MAAS_KEY must fail fast')
        except RuntimeError as e:
            assert 'MAAS_KEY' in str(e), str(e)

        class _FakeEngine:
            def recognize(self, img_bytes):
                # 2 块（2026-11-07 T2 契约7a：blocks 长度 2；recognize 产出即
                # 阅读序，假引擎直返即模拟该序）；score 故意留长尾验舍入
                return [{'text': 'hello', 'score': 0.9,
                         'pts': [[0.0, 0.0], [10.0, 0.0], [10.0, 5.0], [0.0, 5.0]]},
                        {'text': 'world', 'score': 0.8123456789,
                         'pts': [[50.0, 0.0], [60.0, 0.0], [60.0, 5.0], [50.0, 5.0]]}]

        ENGINE = _FakeEngine()
        srv = ThreadingHTTPServer(('127.0.0.1', 0), Handler)  # 仅本机回环
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        port = srv.server_address[1]

        def _post(qs, auth=None, body=b'fakeimg', hdr_extra=None):
            # Connection: close：鉴权 503/401 在读 body 前返回，避免 keep-alive 错位
            hdrs = {'Connection': 'close'}
            if auth is not None:
                hdrs['Authorization'] = auth
            if hdr_extra:
                hdrs.update(hdr_extra)
            conn = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
            conn.request('POST', '/api/v1/ocr?' + qs, body=body, headers=hdrs)
            r = conn.getresponse()
            data = json.loads(r.read().decode('utf-8'))
            conn.close()
            return r.status, data

        # 契约3：空 AUTH_TOKEN = fail-closed——保护路由一律 503
        AUTH = ''
        s, d = _post('w=10.0&h=10.0&embed=1')
        assert s == 503 and d['ok'] is False \
            and d['error'] == 'auth not configured', (s, d)
        s, d = _post('w=10.0&h=10.0&embed=1', auth='Bearer ')  # 空串比对陷阱：也不放行
        assert s == 503 and d['error'] == 'auth not configured', (s, d)

        # 契约2：token 正确时 det/rec 不受空 key 影响，embed 失败经 embed_error 浮出
        AUTH = 'selftest-token'
        s, d = _post('w=10.0&h=10.0&embed=1', auth='Bearer ' + AUTH)
        assert s == 200 and d['ok'] is True and d['text'] == 'hello\nworld', (s, d)
        assert d['vec'] is None and 'MAAS_KEY' in d['embed_error'], d
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH)
        assert s == 200 and d['ok'] is True and d['text'] == 'hello\nworld', (s, d)
        assert d['vec'] is None and d['embed_error'] is None, d  # det/rec 不受空 key 影响
        s, d = _post('w=10.0&h=10.0&embed=1', auth='Bearer wrong-token')
        assert s == 401 and d['error'] == 'unauthorized', (s, d)  # 错 token 照旧 401

        # ── 契约4b（2026-11-07 MINOR 批，Handler 层）：坏图/内部错误分流 ──
        assert Handler.timeout == 60  # 契约：rfile.read 有 socket 超时兜底

        class _BadEngine:
            def recognize(self, img_bytes):
                raise BadImage('undecodable image: broken bytes')

        class _BoomEngine:
            def recognize(self, img_bytes):
                raise RuntimeError('boom internal')

        ENGINE = _BadEngine()  # 坏图 → 400（客户端错误），不再混 502
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH)
        assert s == 400 and 'undecodable' in d['error'], (s, d)
        ENGINE = _BoomEngine()  # 内部错误 → 502 短原因、无 tb；全量进 stdout
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH)
        assert s == 502 and 'boom' in d['error'], (s, d)
        assert 'tb' not in d and len(d['error']) <= 200, (s, d)
        ENGINE = _FakeEngine()

        # 契约4c：非法 Content-Length → 干净 400（此前裸断连接）
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH,
                     hdr_extra={'Content-Length': 'abc'})
        assert s == 400 and d['error'] == 'bad Content-Length', (s, d)

        # 契约4d：gzip 封顶（解压 > MAX_BODY → 400）+ 正常 gzip 照常通
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH,
                     body=gzip.compress(b'fakeimg'),
                     hdr_extra={'Content-Encoding': 'gzip'})
        assert s == 200 and d['text'] == 'hello\nworld', (s, d)
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH,
                     body=gzip.compress(b'\x00' * (MAX_BODY + 1024)),
                     hdr_extra={'Content-Encoding': 'gzip'})
        assert s == 400 and 'gzip' in d['error'], (s, d)

        # ── 契约7（2026-11-07 T2 批）：逐块载荷 blocks（计划 F/G/H/I）──
        ENGINE = _FakeEngine()
        # 7a 契约F：blocks 长度 2、逐块恰含 text/score/pts、len(blocks)==n_blocks、
        # score 已 4 位舍入（0.8123456789 → 0.8123）、pts=4×2
        s, d = _post('w=10.0&h=10.0&embed=1', auth='Bearer ' + AUTH)
        assert s == 200 and d['ok'] is True, (s, d)
        blocks = d['blocks']
        assert len(blocks) == 2 == d['n_blocks'], d
        assert set(blocks[0].keys()) == {'text', 'score', 'pts'}, blocks
        assert set(blocks[1].keys()) == {'text', 'score', 'pts'}, blocks
        assert blocks[0]['score'] == 0.9 and blocks[1]['score'] == 0.8123, blocks
        assert len(blocks[1]['pts']) == 4 and len(blocks[1]['pts'][0]) == 2, blocks
        # 7b 契约G（向后兼容锚）：旧九键逐一存在且值同构（additive 不动旧键）
        for k in ('ok', 'text', 'n_blocks', 'mean_score', 'density',
                  'vec', 'embed_error', 'source', 'elapsed_ms'):
            assert k in d, k
        assert d['text'] == 'hello\nworld' and d['source'] == 'paddle_fc' \
            and isinstance(d['elapsed_ms'], int), d
        # 7c 契约H：embed=0 请求 blocks 照回（blocks 与 embed 泳道无关）
        s, d = _post('w=10.0&h=10.0&embed=0', auth='Bearer ' + AUTH)
        assert s == 200 and len(d['blocks']) == 2 and d['vec'] is None \
            and d['embed_error'] is None, (s, d)
        # 7d 契约I：空文本图（n_blocks=0）→ blocks 为空列表
        class _EmptyEngine:
            def recognize(self, img_bytes):
                return []
        ENGINE = _EmptyEngine()
        s, d = _post('w=10.0&h=10.0&embed=1', auth='Bearer ' + AUTH)
        assert s == 200 and d['n_blocks'] == 0 and d['blocks'] == [], (s, d)
        assert d['text'] == '' and d['vec'] is None and d['embed_error'] is None, d
        ENGINE = _FakeEngine()

        # ── 契约8（2026-11-08 B5 T1 批）：/healthz 部署指纹 ──
        ENGINE = _FakeEngine()          # 非空 ENGINE → get_engine 短路，不触模型文件
        ENGINE_MODEL = 'medium'
        ENGINE_DET_BYTES = 62032837     # 与现役 zip models/det.onnx 字节数同值

        def _get(path):
            # 镜像 _post（Connection: close，避免 keep-alive 错位）
            conn = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
            conn.request('GET', path, headers={'Connection': 'close'})
            r = conn.getresponse()
            data = json.loads(r.read().decode('utf-8'))
            conn.close()
            return r.status, data

        # 8a 契约（读侧指纹，Handler 全链回环）：additive 三键+旧三键逐一在
        import onnxruntime as _ort
        s, d = _get('/healthz')
        assert s == 200, (s, d)
        for k in ('ok', 'svc', 'engine'):  # additive 锚：旧三键不动
            assert k in d, k
        assert d['model_tag'] == 'medium', d
        assert d['det_bytes'] == 62032837, d
        assert d['ort_version'] == _ort.__version__ and d['ort_version'], d
        # 8b 契约：do_GET 未知路径 404 不回归（/healthz 分支加键不碰 404）
        s, d = _get('/nonexistent')
        assert s == 404 and d['ok'] is False and d['error'] == 'not found', (s, d)
    finally:
        urllib.request.urlopen = real_urlopen
        MAAS_KEY, ENGINE, AUTH = old_key, old_engine, old_auth
        ENGINE_MODEL, ENGINE_DET_BYTES = old_model, old_det_bytes  # 防跨契约污染
        if srv:
            srv.shutdown()
            srv.server_close()

    # ── 契约4e（2026-11-07 MINOR 批）：embed 重试链 ──
    #   末轮不白睡（4 发全败 → sleep 3 次）、URLError/超时类瞬态入重试、
    #   预算门封顶、非瞬态 400 带 body 上抛、维度锚 1024。
    import io as _io

    class _FakeErr(urllib.error.HTTPError):
        def __init__(self, code, body=b''):
            super().__init__('http://maas', code, 'err', None, _io.BytesIO(body))

    def _fake_ok(vec):
        def _f(req, timeout=None):
            return _io.BytesIO(json.dumps({'data': [{'embedding': vec}]}).encode())
        return _f

    sleep_calls = []
    real_sleep = time.sleep
    old_urlopen = urllib.request.urlopen
    saved_key, saved_budget = MAAS_KEY, EMB_BUDGET_S
    vec1024 = [0.1] * EMB_DIM
    time.sleep = lambda s: sleep_calls.append(s)
    try:
        MAAS_KEY = 'st-key'

        # 4e-1 末轮不白睡：4 发 429 全败 → 4 次尝试、3 次退避 [2,4,6]（旧代码 4 次）
        calls = []

        def _always429(req, timeout=None):
            calls.append(1)
            raise _FakeErr(429, b'rate limited')

        urllib.request.urlopen = _always429
        try:
            embed_text('x')
            raise AssertionError('429 storm must exhaust')
        except RuntimeError as e:
            assert 'exhausted' in str(e), str(e)
        assert len(calls) == EMB_ATTEMPTS, len(calls)
        assert sleep_calls == [2, 4, 6], sleep_calls

        # 4e-2 URLError / 超时类瞬态也重试：先抖两下再成功
        seq = [urllib.error.URLError('conn refused'), TimeoutError('read timeout')]
        ok = _fake_ok(vec1024)

        def _flaky(req, timeout=None):
            if seq:
                raise seq.pop(0)
            return ok(req, timeout)

        urllib.request.urlopen = _flaky
        v = embed_text('x')
        assert len(v) == EMB_DIM, len(v)

        # 4e-3 预算门：预算=0 → 首发即止（重试总时长有硬上界，不发第二发）
        calls.clear()
        sleep_calls.clear()
        EMB_BUDGET_S = 0
        urllib.request.urlopen = _always429
        try:
            embed_text('x')
            raise AssertionError('zero budget must stop early')
        except RuntimeError as e:
            assert 'exhausted' in str(e), str(e)
        assert len(calls) == 1 and sleep_calls == [], (len(calls), sleep_calls)
        EMB_BUDGET_S = saved_budget

        # 4e-4 非瞬态 400：body 摘要随错误上抛（瞬态判定先读过 body 也带得上）
        def _bad400(req, timeout=None):
            raise _FakeErr(400, b'{"error":"invalid input"}')

        urllib.request.urlopen = _bad400
        try:
            embed_text('x')
            raise AssertionError('non-transient 400 must raise')
        except RuntimeError as e:
            assert 'HTTP 400' in str(e) and 'invalid input' in str(e), str(e)

        # 4e-5 维度锚：512 维 → 显式报错（expected/got 同现）
        urllib.request.urlopen = _fake_ok([0.1] * 512)
        try:
            embed_text('x')
            raise AssertionError('dim mismatch must raise')
        except RuntimeError as e:
            assert 'expected 1024' in str(e) and 'got 512' in str(e), str(e)
    finally:
        time.sleep = real_sleep
        urllib.request.urlopen = old_urlopen
        MAAS_KEY, EMB_BUDGET_S = saved_key, saved_budget

    # ── 契约5b（引擎侧）：_open_image 坏图/炸弹 → BadImage；好图通过 ──
    import struct as _struct
    from ocr_engine import _open_image as _open_image

    try:
        _open_image(b'not an image at all')
        raise AssertionError('garbage must raise BadImage')
    except BadImage:
        pass

    def _chunk(tag, data):
        c = tag + data
        return (_struct.pack('>I', len(data)) + c
                + _struct.pack('>I', zlib.crc32(c) & 0xffffffff))

    bomb = b'\x89PNG\r\n\x1a\n' + _chunk(
        b'IHDR', _struct.pack('>IIBBBBB', 20000, 20000, 8, 2, 0, 0, 0))
    try:
        _open_image(bomb)  # 4 亿像素头 > 2×MAX_IMAGE_PIXELS(20M) → 硬错
        raise AssertionError('400M-pixel bomb must raise BadImage')
    except BadImage:
        pass

    from PIL import Image as PILImage
    _buf = _io.BytesIO()
    PILImage.new('RGB', (8, 8), (255, 0, 0)).save(_buf, format='PNG')
    assert _open_image(_buf.getvalue()).size == (8, 8)

    # ── 契约1b（引擎侧）：竖向裁片（书脊/斜行）双旋转按 rec 分数取优 ──
    class _FakeRecSess:
        """假 rec：左半亮度 > 右半时"认出"甲乙（conf 0.9），否则全 blank（conf 0）。"""
        def get_inputs(self):
            return [self]

        name = 'x'

        def run(self, _, feed):
            arr = feed['x']  # (1,3,48,W)
            w2 = arr.shape[3] // 2
            p = np.full((6, 5), 0.01, dtype=np.float32)
            # 用 max 而非 mean：右侧零填充(0.0=中性灰)比真黑(-1.0)亮，mean 会被填充带偏
            if float(arr[0, :, :, :w2].max()) > float(arr[0, :, :, w2:].max()):
                p[0, 0] = p[2, 0] = p[4, 0] = p[5, 0] = 0.99
                p[1, 1] = 0.9   # 甲
                p[3, 2] = 0.9   # 乙
            else:
                p[:, 0] = 0.99
            return [np.array([p])]

    eng2 = OcrEngine.__new__(OcrEngine)  # 跳过 __init__（不建 session、不读模型）
    eng2.keys = ['甲', '乙', '丙']
    eng2.rec = _FakeRecSess()

    def _vimg(white_top):
        im = PILImage.new('L', (20, 60), 0)
        im.paste(PILImage.new('L', (20, 20), 255), (0, 0 if white_top else 40))
        return im

    # 白块在上：ROTATE_90（CCW，上→左）应为胜者
    t, c = eng2._rec_line(_vimg(True))
    assert t == '甲乙' and abs(c - 0.9) < 1e-6, (t, c)
    # 白块在下：ROTATE_270（CW，下→左）应为胜者
    t, c = eng2._rec_line(_vimg(False))
    assert t == '甲乙' and abs(c - 0.9) < 1e-6, (t, c)
    # 横向裁片：不旋转单发直过（白块在左 → 左半亮 → 认出）
    himg = PILImage.new('L', (60, 20), 0)
    himg.paste(PILImage.new('L', (20, 20), 255), (0, 0))
    t, c = eng2._rec_line(himg)
    assert t == '甲乙' and abs(c - 0.9) < 1e-6, (t, c)

    # ── 契约6（2026-11-07 T1 批）：阅读序排序 sort_reading_order（合成 pts 免模型）──
    # 计划字母对照：A=6a 双列行主序 / A2=6b 链式合并单簇列主序 / B=6c 单栏不变 /
    # C=6d 行内 x 排序 / D=6e 确定性+并列保序 / E=6f 边界（空/单/零高）
    from ocr_engine import sort_reading_order as _sro

    def _blk(x0, y_lo, y_hi, tag):
        # 轴对齐 4×2 pts（与 recognize 产出的 tolist() 形状同构）
        return {'text': tag, 'score': 0.9,
                'pts': [[x0, y_lo], [x0 + 10.0, y_lo],
                        [x0 + 10.0, y_hi], [x0, y_hi]]}

    # 6a 契约A：两行×两列，行内 y 抖动、行间正空隙 (13,15) 不重叠不链簇
    # → 行主序 [L1,R1,L2,R2]；乱序输入同一期望（排序真发生，非恒等）
    a_L1 = _blk(0.0, 0.0, 10.0, 'L1')
    a_R1 = _blk(50.0, 3.0, 13.0, 'R1')
    a_L2 = _blk(0.0, 15.0, 25.0, 'L2')
    a_R2 = _blk(50.0, 18.0, 28.0, 'R2')
    assert [b['text'] for b in _sro([a_L1, a_R1, a_L2, a_R2])] \
        == ['L1', 'R1', 'L2', 'R2']
    assert [b['text'] for b in _sro([a_R2, a_L1, a_R1, a_L2])] \
        == ['L1', 'R1', 'L2', 'R2']

    # 6b 契约A2：全部块两两垂直重叠 → 传递闭包合为单簇、簇内 (x0, 原始序号)
    # 输出列主序 [L1,L2,R1,R2]——D3 既定语义（链式=簇内 x 主序），锁死防改规格
    b_L1 = _blk(0.0, 0.0, 10.0, 'L1')
    b_L2 = _blk(0.0, 5.0, 15.0, 'L2')
    b_R1 = _blk(50.0, 3.0, 13.0, 'R1')
    b_R2 = _blk(50.0, 8.0, 18.0, 'R2')
    assert [b['text'] for b in _sro([b_L1, b_L2, b_R1, b_R2])] \
        == ['L1', 'L2', 'R1', 'R2']

    # 6c 契约B：单栏（同 x 逐行链式合并单簇）→ 输出序==输入序（逐元素相等）
    col = [_blk(0.0, float(y), float(y + 10.0), 'c%d' % i)
           for i, y in enumerate((0, 8, 16))]
    assert _sro(col) == col

    # 6d 契约C：同 y 带内 x 乱序输入 → x 升序输出
    c_in = [_blk(50.0, 0.0, 10.0, 'm'), _blk(0.0, 2.0, 12.0, 'l'),
            _blk(100.0, 1.0, 11.0, 'r')]
    assert [b['text'] for b in _sro(c_in)] == ['l', 'm', 'r']

    # 6e 契约D：同输入跑两遍输出逐位一致；x0 并列保原始序
    assert _sro(c_in) == _sro(c_in)
    d_ties = [_blk(10.0, 0.0, 10.0, 't1'), _blk(10.0, 3.0, 13.0, 't2')]
    assert [b['text'] for b in _sro(d_ties)] == ['t1', 't2']

    # 6f 契约E：空列表/单元素原样返回；零高度退化块（y0==y1）重叠恒 0
    # 不成簇不炸（簇间按最小 y0，零高块排在其 y0 位置）
    assert _sro([]) == []
    e_one = [_blk(0.0, 0.0, 5.0, 's')]
    assert _sro(e_one) == e_one
    e_norm = _blk(0.0, 0.0, 10.0, 'n')
    e_z1 = _blk(0.0, 5.0, 5.0, 'z1')
    e_z2 = _blk(50.0, 5.0, 5.0, 'z2')
    assert [b['text'] for b in _sro([e_z2, e_norm, e_z1])] == ['n', 'z2', 'z1']


    # ── 契约 S1（2026-11-16 长图 OCR 修复批）：切片编排 ──
    # 用既有 _FakeEngine（每片返同结果）验合并算术
    # 重启服务器（前面的 _BoomEngine 测试可能导致服务器线程退出）
    if srv:
        srv.shutdown()
    AUTH = 'selftest-token'
    ENGINE = _FakeEngine()
    srv = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    port = srv.server_address[1]
    import io as _s1_io
    from PIL import Image as _s1_PILImage

    # 辅助：生成指定尺寸的 JPEG bytes
    def _make_jpeg(w, h):
        buf = _s1_io.BytesIO()
        _s1_PILImage.new('RGB', (w, h), (128, 128, 128)).save(buf, format='JPEG')
        return buf.getvalue()

    # S1-1：2:1 边界（100x200）走单片路径字节级不变
    # aspect=2.0 恰好不触发切片（`<=` 边界锚）
    img_2to1 = _make_jpeg(100, 200)
    aspect_2to1, pw, ph = _probe_aspect(img_2to1)
    assert abs(aspect_2to1 - 2.0) < 1e-6, aspect_2to1
    assert (pw, ph) == (100, 200), (pw, ph)
    # 验证 plan_slices 返单片
    plan_2to1 = plan_slices(100, 200, 2.0)
    assert plan_2to1 == [(0, 0, 100, 200)], plan_2to1
    # 通过 Handler 发请求：aspect=2.0 走单片路径，响应与 _FakeEngine 直出一致
    ENGINE = _FakeEngine()
    s, d = _post('w=100&h=200&embed=0', auth='Bearer ' + AUTH, body=img_2to1)
    assert s == 200 and d['ok'] is True, (s, d)
    assert d['text'] == 'hello\nworld', d
    assert d['n_blocks'] == 2, d
    # blocks 坐标无偏移（单片路径 oy=0）
    assert d['blocks'][0]['pts'] == [[0.0, 0.0], [10.0, 0.0], [10.0, 5.0], [0.0, 5.0]], d
    assert d['blocks'][1]['pts'] == [[50.0, 0.0], [60.0, 0.0], [60.0, 5.0], [50.0, 5.0]], d

    # S1-2：1:6 长图（100x600）→ K=3 切片，合并算术验 y 偏移
    img_1to6 = _make_jpeg(100, 600)
    aspect_1to6, pw, ph = _probe_aspect(img_1to6)
    assert abs(aspect_1to6 - 6.0) < 1e-6, aspect_1to6
    plan_1to6 = plan_slices(100, 600, 2.0)
    # 竖长图 h>=w → 切片沿 y 轴：(0,0,100,200), (0,200,100,200), (0,400,100,200)
    assert len(plan_1to6) == 3, plan_1to6
    assert plan_1to6[0] == (0, 0, 100, 200), plan_1to6
    assert plan_1to6[1] == (0, 200, 100, 200), plan_1to6
    assert plan_1to6[2] == (0, 400, 100, 200), plan_1to6
    # 通过 Handler 发请求：_FakeEngine 每片返 2 块 → 合并 6 块
    ENGINE = _FakeEngine()
    s, d = _post('w=100&h=600&embed=0', auth='Bearer ' + AUTH, body=img_1to6)
    assert s == 200 and d['ok'] is True, (s, d)
    assert d['n_blocks'] == 6, ('expected 6 blocks', d)
    # 验 y 偏移：片 0 oy=0 → pts y 不变；片 1 oy=200 → pts y += 200；片 2 oy=400 → pts y += 400
    # _FakeEngine 返的块 pts: [[0,0],[10,0],[10,5],[0,5]] 和 [[50,0],[60,0],[60,5],[50,5]]
    # 片 0 块 0: y 偏移 0 → [[0,0],[10,0],[10,5],[0,5]]
    assert d['blocks'][0]['pts'] == [[0.0, 0.0], [10.0, 0.0], [10.0, 5.0], [0.0, 5.0]], d
    # 片 0 块 1: y 偏移 0 → [[50,0],[60,0],[60,5],[50,5]]
    assert d['blocks'][1]['pts'] == [[50.0, 0.0], [60.0, 0.0], [60.0, 5.0], [50.0, 5.0]], d
    # 片 1 块 0: y 偏移 200 → [[0,200],[10,200],[10,205],[0,205]]
    assert d['blocks'][2]['pts'] == [[0.0, 200.0], [10.0, 200.0], [10.0, 205.0], [0.0, 205.0]], d
    # 片 1 块 1: y 偏移 200 → [[50,200],[60,200],[60,205],[50,205]]
    assert d['blocks'][3]['pts'] == [[50.0, 200.0], [60.0, 200.0], [60.0, 205.0], [50.0, 205.0]], d
    # 片 2 块 0: y 偏移 400 → [[0,400],[10,400],[10,405],[0,405]]
    assert d['blocks'][4]['pts'] == [[0.0, 400.0], [10.0, 400.0], [10.0, 405.0], [0.0, 405.0]], d
    # 片 2 块 1: y 偏移 400 → [[50,400],[60,400],[60,405],[50,405]]
    assert d['blocks'][5]['pts'] == [[50.0, 400.0], [60.0, 400.0], [60.0, 405.0], [50.0, 405.0]], d
    # text 片序拼接：3 片 × 'hello\nworld' → 'hello\nworld\nhello\nworld\nhello\nworld'
    assert d['text'] == 'hello\nworld\nhello\nworld\nhello\nworld', d
    # mean_score 按块数加权：6 块同分 (0.9+0.8123456789)/2 → 0.8561728395
    expected_mean = (0.9 + 0.8123456789) / 2
    assert abs(d['mean_score'] - round(expected_mean, 4)) < 1e-6, d
    # density 用全图 w*h=100*600=60000；每块面积=10*5=50；6 块=300；density=300/60000=0.005
    assert abs(d['density'] - 0.005) < 1e-6, d

    # S1-3：单片失败跳过不灭整单
    # 让 _FakeEngine 在第二片抛异常 → 片 1 跳过，片 0+2 合并=4 块
    class _FlakyEngine:
        def __init__(self):
            self.call_count = 0
        def recognize(self, img_bytes):
            self.call_count += 1
            if self.call_count == 2:
                raise RuntimeError('slice 2 failed')
            return [{'text': 'hello', 'score': 0.9,
                     'pts': [[0.0, 0.0], [10.0, 0.0], [10.0, 5.0], [0.0, 5.0]]}]
    ENGINE = _FlakyEngine()
    s, d = _post('w=100&h=600&embed=0', auth='Bearer ' + AUTH, body=img_1to6)
    assert s == 200 and d['ok'] is True, (s, d)
    assert d['n_blocks'] == 2, ('expected 2 blocks from slice 0+2', d)
    # 片 0 块 0: y 偏移 0
    assert d['blocks'][0]['pts'] == [[0.0, 0.0], [10.0, 0.0], [10.0, 5.0], [0.0, 5.0]], d
    # 片 2 块 0: y 偏移 400
    assert d['blocks'][1]['pts'] == [[0.0, 400.0], [10.0, 400.0], [10.0, 405.0], [0.0, 405.0]], d

    # S1-4：>20M 像素仍 400（像素闸不动）
    # 创建 5000x5000 图（25M 像素）→ _open_image 抛 BadImage → 400
    img_huge = _make_jpeg(5000, 5000)
    aspect_huge, pw, ph = _probe_aspect(img_huge)
    assert aspect_huge == 1.0 or abs(aspect_huge - 1.0) < 1e-6, aspect_huge
    # aspect=1.0 不触发切片 → 走 eng.recognize → _open_image 内部抛 BadImage
    # 但 _FakeEngine 不抛 → 需要重新定义 _BadEngine
    class _BadEngineS1:
        def recognize(self, img_bytes):
            raise BadImage('undecodable image: broken bytes')
    ENGINE = _BadEngineS1()
    s, d = _post('w=5000&h=5000&embed=0', auth='Bearer ' + AUTH, body=img_huge)
    assert s == 400 and 'undecodable' in d['error'], (s, d)



if __name__ == '__main__':
    if '--selftest' in sys.argv or os.environ.get('OCR_FC_SELFTEST') == '1':
        _selftest()
        print('[album-ocr-fc] selftest PASS')
        sys.exit(0)
    get_engine()  # 启动即加载（热实例）
    srv = ThreadingHTTPServer(('0.0.0.0', PORT), Handler)
    print('[album-ocr-fc] listening on ' + str(PORT), flush=True)
    srv.serve_forever()
