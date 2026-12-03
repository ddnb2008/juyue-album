#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""standalone face FC：独立人脸检测+嵌入函数（与 enrich FC 完全解耦）。

路由：
  POST /face   — Bearer ENRICH_TOKEN 鉴权，multipart image 字段，返回 JSON
  GET  /facez  — 健康检查，无鉴权（B5 T3 起含部署指纹：模型 sha8/字节 +
                 ort/numpy/pillow 版本，部署漂移 GET 一次当场现形）

环境变量：
  PORT=9000           监听端口
  ENRICH_TOKEN        必填（空则 sys.exit(1)）——与 enrich FC 同值，
                      Dart 客户端用 AppSecrets.enrichToken 同时打两个端点

依赖：仅 numpy/pillow/onnxruntime（requirements.txt 三件套），HTTP 层纯 stdlib。
"""
import hmac
import io
import json
import os
import sys
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from PIL import UnidentifiedImageError

# ── 环境变量 ──────────────────────────────────────────────────────────
PORT = int(os.environ.get('PORT', '9000'))
ENRICH_TOKEN = os.environ.get('ENRICH_TOKEN', '')
if not ENRICH_TOKEN:
    print('[face-fc] ERROR: ENRICH_TOKEN env is empty — refusing to start',
          flush=True)
    sys.exit(1)


def token_ok(auth):
    """Bearer 比对走 hmac.compare_digest（常量时间，review MINOR[auth]）；
    按字节比较，含非 ASCII 的伪造头静默拒绝而非 TypeError。"""
    return hmac.compare_digest(auth.encode('utf-8'),
                               ('Bearer ' + ENRICH_TOKEN).encode('utf-8'))

# ── 背压闸门（2C2G OOM/线程堆积防线）─────────────────────────────────
MAX_BODY_BYTES = 32 * 1024 * 1024  # body 体积上限 32MB：超过直接 413，不读入内存
_pipeline_slots = threading.Semaphore(6)  # 并发上限 6：detect+embed 重路径最多 6 个同时跑，超限排队等待


def body_too_large(n):
    """body 体积判定（纯函数，selftest 可离线锁）：超上限 → True → 调用方回 413。"""
    return n > MAX_BODY_BYTES


# ── multipart 解析（从 enrich app.py 逐字节复制，stdlib 实现）────────
def parse_multipart(content_type, body):
    """字节级 multipart 解析（2026-09-17 OOM 修复）：email 解析器要把
    整个 body 转 latin-1 str 再转回 bytes（2-3 倍内存），多 MB 原图 ×
    并发直接把实例顶爆。客户端是我们自己的 EnrichClient，boundary 从
    Content-Type 头取，按字节切。"""
    boundary = None
    for seg in content_type.split(';'):
        seg = seg.strip()
        if seg.lower().startswith('boundary='):
            boundary = seg.split('=', 1)[1].strip('"').encode('latin-1')
            break
    if not boundary:
        raise ValueError('multipart boundary missing')
    delim = b'--' + boundary
    result = {}
    # 切分点：每个 part 以 \r\n--boundary\r\n 开始；首 part 前可能无 \r\n。
    parts = body.split(delim)
    for raw in parts:
        if not raw or raw in (b'--', b'--\r\n') or raw.startswith(b'\r\n--'):
            continue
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
                try:
                    s = line.decode('utf-8', errors='replace')
                    for kv in s.split(';'):
                        kv = kv.strip()
                        if kv.startswith('name='):
                            name = kv[5:].strip('"')
                except Exception:
                    pass
                break
        if name:
            result[name] = payload
    return result


# ── numpy 标量 → Python 原生类型（json.dumps 不认 float32）──────────
def _to_native(obj):
    """递归把 numpy 标量/数组转 Python 原生类型。"""
    if isinstance(obj, dict):
        return {k: _to_native(v) for k, v in obj.items()}
    elif isinstance(obj, list):
        return [_to_native(x) for x in obj]
    elif hasattr(obj, 'item'):  # numpy scalar
        return obj.item()
    return obj


# ── HTTP Handler ──────────────────────────────────────────────────────
class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 60  # handler socket 超时 60s：客户端上传停滞时不永久悬挂工作线程

    def _send(self, code, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        if self.close_connection:
            # keep-alive 守卫（review MINOR[keepalive]）：提前返回未消费 body，
            # 必须诚实告知客户端关连接，残留字节不能喂给下一请求的解析器
            self.send_header('Connection', 'close')
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == '/facez':
            # 健康检查：无鉴权，懒加载模型探测
            import face_pipeline
            try:
                face_pipeline._get_det_session()
                det_loaded = True
            except Exception:
                det_loaded = False
            try:
                face_pipeline._get_rec_session()
                emb_loaded = True
            except Exception:
                emb_loaded = False
            self._send(200, {
                'ok': det_loaded and emb_loaded,
                'models': 'det10gfp16+r50fp16',
                'face_calls': face_pipeline.get_face_calls(),
                'det_loaded': det_loaded,
                'emb_loaded': emb_loaded,
                # B5 T3 部署指纹（additive 恒回无开关，D3）：模型 sha8+字节+
                # 三库版本，一次性流式哈希+模块缓存——半部署/换包漏传/依赖漂移
                # 在 GET 通道当场现形（POST 行为指纹与 GET 路由指纹分离锚）。
                'fingerprint': face_pipeline.deploy_fingerprint(),
            })
            return
        self._send(404, {'ok': False, 'error': 'not found'})

    def do_POST(self):
        # keep-alive 守卫：下面任何提前返回都不消费请求 body，残留字节会被
        # 同连接下一请求的解析器当请求行吞掉——先按关连接处理，body 完整
        # 读毕才恢复 keep-alive（review MINOR[keepalive]）。
        self.close_connection = True
        if self.path != '/face':
            self._send(404, {'ok': False, 'error': 'not found'})
            return
        # Bearer 鉴权
        auth = self.headers.get('Authorization', '')
        if not token_ok(auth):
            self._send(401, {'ok': False, 'error': 'unauthorized'})
            return
        # multipart 检查
        ct = self.headers.get('Content-Type', '')
        if 'multipart/form-data' not in ct:
            self._send(400, {'ok': False, 'error': 'multipart required'})
            return
        # 读 body
        n = int(self.headers.get('Content-Length', 0) or 0)
        if body_too_large(n):
            # 体积上限 32MB：超大 body 直接拒绝，不读入内存（OOM 防线）
            self._send(413, {'ok': False, 'error': 'body too large'})
            return
        body = self.rfile.read(n) if n > 0 else b''
        if n > 0 and len(body) == n:
            self.close_connection = False  # body 已消费干净，keep-alive 恢复
        if not body:
            self._send(400, {'ok': False, 'error': 'empty body'})
            return
        # 解析 multipart
        try:
            fields = parse_multipart(ct, body)
        except Exception as e:
            self._send(400, {'ok': False,
                             'error': 'parse multipart: ' + str(e)[:100]})
            return
        img = fields.get('image')
        if not img:
            self._send(400, {'ok': False, 'error': 'image field missing'})
            return
        # 释放 body 引用（大图内存友好）
        body = None
        fields = None
        try:
            import face_pipeline
            # 并发闸 6：超限请求在此排队等待（自然排队，不报错）
            _pipeline_slots.acquire()
            try:
                result = face_pipeline.face_pipeline(img)
            finally:
                _pipeline_slots.release()
            result = _to_native(result)
            self._send(200, result)
        except UnidentifiedImageError as e:
            # review MINOR[codec]：Pillow 不认的格式（HEIC/AVIF 等）→ 415，
            # 客户端不应重试（转码是客户端责任）；旧行为 500 会被无限重试
            print(f'[face-fc] 415 unsupported media: {e}', flush=True)
            self._send(415, {'ok': False,
                             'error': 'unsupported media type: '
                                      'transcode HEIC/AVIF to JPEG client-side'})
        except Exception as e:
            # review MINOR[deploy-log]：500 必须 print 完整 traceback 到 stdout
            # （FC 云控制台日志通道），server/README.md 排障指引才成立
            print(f'[face-fc] 500: {traceback.format_exc()}', flush=True)
            self._send(500, {'ok': False, 'error': str(e)[:200]})

    def log_message(self, fmt, *args):
        pass  # 抑制默认请求日志


def _selftest_http():
    """进程内真服务 HTTP 契约（不加载模型文件）：
    ① 401 + 未消费 body → Connection: close 且服务器真实关 socket（keep-alive 毒化守卫）
    ② 对 token + 垃圾图 → 415（不再 500 诱发无限重试）
    ①用裸 socket：http.client 在 Connection: close 后会静默重开新连接，测不出服务端关连接。"""
    import socket as _socket
    from http.client import HTTPConnection
    srv = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        port = srv.server_address[1]
        body = (b'--B\r\nContent-Disposition: form-data; name="image"\r\n\r\n'
                b'xx\r\n--B--\r\n')
        # ① 错 token：401，连接必须带 Connection: close 并真实关闭
        s = _socket.create_connection(('127.0.0.1', port), timeout=5)
        req = (f'POST /face HTTP/1.1\r\nHost: t\r\nAuthorization: Bearer wrong\r\n'
               f'Content-Type: multipart/form-data; boundary=B\r\n'
               f'Content-Length: {len(body)}\r\n\r\n').encode('ascii') + body
        s.sendall(req)
        buf = b''
        while b'\r\n\r\n' not in buf:
            buf += s.recv(4096)
        head, rest = buf.split(b'\r\n\r\n', 1)
        assert b'401' in head.split(b'\r\n')[0], f'want 401, got {head[:40]}'
        assert b'connection: close' in head.lower(), \
            '401 with unread body must send Connection: close'
        while True:  # 收完 body 后必须等到 EOF=服务器关连接；超时=仍存活=契约破
            try:
                piece = s.recv(4096)
            except _socket.timeout:
                raise AssertionError(
                    'server kept connection open after 401 '
                    '(unread body poisons keep-alive)')
            if not piece:
                break  # EOF = 服务器已关，正确
            rest += piece
        s.close()
        # ② 对 token + 垃圾图字节 → 415
        c = HTTPConnection('127.0.0.1', port, timeout=10)
        c.request('POST', '/face', body=body,
                  headers={'Authorization': 'Bearer dummy',
                           'Content-Type': 'multipart/form-data; boundary=B',
                           'Content-Length': str(len(body))})
        r = c.getresponse()
        payload = json.loads(r.read())
        assert r.status == 415, f'garbage image: want 415, got {r.status}'
        assert 'unsupported' in payload['error']
        c.close()
    finally:
        srv.shutdown()


def _selftest_get(path):
    """_selftest_http 的 GET 通道镜像（B5 T3 契约⑧d）：进程内真服务，
    GET → (status, payload dict)，用毕即关。"""
    from http.client import HTTPConnection
    srv = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        c = HTTPConnection('127.0.0.1', srv.server_address[1], timeout=10)
        c.request('GET', path)
        r = c.getresponse()
        payload = json.loads(r.read())
        c.close()
        return r.status, payload
    finally:
        srv.shutdown()


# ── 启动 ──────────────────────────────────────────────────────────────
if __name__ == '__main__':
    print(f'[face-fc] token configured: {"yes" if ENRICH_TOKEN else "no"}',
          flush=True)
    # review MINOR[deploy-log]：det_path/emb_path 死局部变量与退役模型名
    # （det_10g.onnx/r50_int8dyn.onnx）印屏整段删除——模型路径真源在
    # face_pipeline.DET/EMB_MODEL_PATH（懒加载，boot 不 import ort），
    # 部署指纹看 /facez 的 models 字段。
    # selftest：背压闸门离线契约（无网络/无模型加载）。FACE_FC_SELFTEST=1 跑完即退，
    # 否则照常起服（assert 失败 = 非零退出，部署前自检同样生效）。
    if os.environ.get('FACE_FC_SELFTEST'):
        # ① 体积上限判定：≤32MB 放行，>32MB → 413
        assert not body_too_large(0)
        assert not body_too_large(1)
        assert not body_too_large(MAX_BODY_BYTES)
        assert body_too_large(MAX_BODY_BYTES + 1)
        assert body_too_large(MAX_BODY_BYTES * 100)
        # ② 并发闸 6：许可非阻塞全取成功、第 7 个立即拒绝（不阻塞）、释放后可再取
        got = 0
        while _pipeline_slots.acquire(blocking=False):
            got += 1
        assert got == 6, f'permits: got {got}, want 6'
        assert not _pipeline_slots.acquire(blocking=False), \
            '7th acquire must fail immediately'
        _pipeline_slots.release()
        assert _pipeline_slots.acquire(blocking=False), \
            'acquire after release must succeed'
        for _ in range(6):
            _pipeline_slots.release()
        # ③ token 比对：compare_digest 接线（常量时间）+ 非 ASCII 头不 TypeError
        assert token_ok('Bearer dummy')
        assert not token_ok('Bearer dummx')
        assert not token_ok('Bearer dummy ')  # 尾空格 = 不同字节串
        assert not token_ok('')
        assert not token_ok('Bearer démo')  # 非 ASCII 伪造头静默拒绝
        # ④ HTTP 契约：401 毒化守卫（Connection: close）+ 垃圾图 415
        _selftest_http()
        # ⑤ EXIF 转正（review MINOR[exif]）：方向 6 的 20×10 侧存图 → 10×20 显示向
        import face_pipeline as _fp
        from PIL import Image as _Img
        _buf = io.BytesIO()
        _ex = _Img.Exif()
        _ex[274] = 6  # Orientation: rotate 90° CW to display
        _Img.new('RGB', (20, 10), (127, 127, 127)).save(
            _buf, format='JPEG', exif=_ex)
        _sampled, _ow, _oh, _s = _fp.decode_sampled(_buf.getvalue())
        assert (_ow, _oh) == (10, 20), \
            f'exif transpose: got {(_ow, _oh)}, want (10, 20)'
        assert _sampled.size == (10, 20)
        # ⑥ 垃圾字节必须抛 UnidentifiedImageError（415 的类型依据）
        try:
            _fp.decode_sampled(b'not-an-image')
            raise AssertionError('garbage bytes must raise UnidentifiedImageError')
        except UnidentifiedImageError:
            pass
        # ⑦ draft 降采样解码 + /face 尺寸回显（B5 T2，D1 真尺寸冻结契约）
        _np = _fp.np
        _ImageOps = _fp.ImageOps

        def _jpg7(w, h, orientation=0):
            _b = io.BytesIO()
            _e = _Img.Exif()
            if orientation:
                _e[274] = orientation
            _Img.new('RGB', (w, h), (30, 60, 90)).save(
                _b, format='JPEG', exif=_e)
            return _b.getvalue()

        # ⑦a sample=1 恒等锚（常规生产链 ≤1280 中图生产行为字节级不变）：
        # draft 目标=原尺寸必须无操作，新路径与旧路径（全量解码→transpose→
        # resize 同尺寸）逐位相等
        _jpg_a = _jpg7(1000, 800)
        _sa, _owa, _oha, _sfa = _fp.decode_sampled(_jpg_a)
        assert (_owa, _oha) == (1000, 800), f'7a orig: {(_owa, _oha)}'
        assert _sfa == 1, f'7a sample: {_sfa}'
        assert _sa.size == (1000, 800), f'7a sampled.size: {_sa.size}'
        _ref = _ImageOps.exif_transpose(_Img.open(io.BytesIO(_jpg_a)))
        _ref = _ref.resize((_ref.size[0], _ref.size[1]), _Img.BILINEAR)
        assert _np.array_equal(_np.asarray(_sa), _np.asarray(_ref)), \
            '7a sample=1 must be byte-identical to legacy full-decode path'
        # ⑦b 大图空间冻结（朴素两行版在此构造性失败）：orig 恒=真尺寸，
        # 非 draft 后的 1700×850——2026-10-19 采样空间事故同类探测器
        _jpg_b = _jpg7(3400, 1700)
        _sb, _owb, _ohb, _sfb = _fp.decode_sampled(_jpg_b)
        assert (_owb, _ohb) == (3400, 1700), \
            f'7b orig must be true size, got {(_owb, _ohb)} (naive draft leak?)'
        assert _sfb == 2, f'7b sample: {_sfb}'
        assert _sb.size == (1700, 850), f'7b sampled: {_sb.size}'
        # ⑦c EXIF 换轴：orientation 6 侧存 4000×3000 → 真尺寸 (3000,4000)，
        # 转正后降采样 (1500,2000)（sample 对转置不变：max 轴同 4000）
        _jpg_c = _jpg7(4000, 3000, orientation=6)
        _sc, _owc, _ohc, _sfc = _fp.decode_sampled(_jpg_c)
        assert (_owc, _ohc) == (3000, 4000), f'7c orig swapped: {(_owc, _ohc)}'
        assert _sfc == 2, f'7c sample: {_sfc}'
        assert _sc.size == (1500, 2000), f'7c sampled: {_sc.size}'
        # ⑦d /face 响应回显端到端（零模型活路径）：假 det session 全零输出被
        # det_thresh 滤空 → faces==[]，根 dict 三回显键与 ⑦b 同输入同值
        class _FakeDetSession:
            def run(self, *_a, **_k):
                # decode_scrfd 布局：outs[0..2]=scores(2·grid²) / [3..5]=bbox(4n) /
                # [6..8]=kps(10n)，level 序 8/16/32 → grid 80/40/20；全零分全被滤
                _sc, _bb, _kp = [], [], []
                for _g in (80, 40, 20):
                    _n = _g * _g * 2  # K_NUM_ANCHORS=2
                    _sc.append(_np.zeros(_n, dtype=_np.float32))
                    _bb.append(_np.zeros(4 * _n, dtype=_np.float32))
                    _kp.append(_np.zeros(10 * _n, dtype=_np.float32))
                return _sc + _bb + _kp

        _det_getter0, _det_name0 = _fp._get_det_session, _fp._det_input_name
        try:
            _fp._get_det_session = lambda: _FakeDetSession()
            _fp._det_input_name = 'x'
            _root = _fp.face_pipeline(_jpg_b)
        finally:
            _fp._get_det_session, _fp._det_input_name = _det_getter0, _det_name0
        assert _root.get('orig_dims') == [3400, 1700], \
            f"7d orig_dims: {_root.get('orig_dims')}"
        assert _root.get('sampled_dims') == [1700, 850], \
            f"7d sampled_dims: {_root.get('sampled_dims')}"
        assert _root.get('sample') == 2, f"7d sample: {_root.get('sample')}"
        assert _root.get('faces') == [], f"7d faces: {_root.get('faces')}"
        assert 'elapsed_ms' in _root, '7d elapsed_ms missing'
        # ⑦e 格式无关 dims：PNG 无解码器 draft 缩放能力 → 全量解码后 resize，
        # dims 契约与 ⑦b 同值（像素不锁）
        _b7e = io.BytesIO()
        _Img.new('RGB', (3400, 1700), (10, 10, 10)).save(_b7e, format='PNG')
        _se, _owe, _ohe, _sfe = _fp.decode_sampled(_b7e.getvalue())
        assert (_owe, _ohe) == (3400, 1700), f'7e orig: {(_owe, _ohe)}'
        assert _sfe == 2, f'7e sample: {_sfe}'
        assert _se.size == (1700, 850), f'7e sampled: {_se.size}'
        # ⑧ 部署指纹（B5 T3，D3 成本分档契约）
        import hashlib as _hashlib
        import tempfile as _tempfile

        def _tmpfile8(payload):
            _fd, _p = _tempfile.mkstemp(suffix='.onnx')
            with os.fdopen(_fd, 'wb') as _f:
                _f.write(payload)
            return _p

        def _patch8(det_path, emb_path):
            _fp.DET_MODEL_PATH = det_path
            _fp.EMB_MODEL_PATH = emb_path

        # ⑧a 哈希 oracle：合成临时文件 → deploy_fingerprint() 与手算
        # hashlib.sha256(...).hexdigest()[:8] 逐键相等、字节计数精确
        _det_bytes8, _emb_bytes8 = b'A' * 100000, b'B' * 200000
        _p8d_, _p8e_ = _tmpfile8(_det_bytes8), _tmpfile8(_emb_bytes8)
        _det0, _emb0 = _fp.DET_MODEL_PATH, _fp.EMB_MODEL_PATH
        try:
            _patch8(_p8d_, _p8e_)
            _fpr = _fp.deploy_fingerprint()
            assert _fpr['det_sha8'] == \
                _hashlib.sha256(_det_bytes8).hexdigest()[:8], \
                f"8a det_sha8: {_fpr['det_sha8']}"
            assert _fpr['emb_sha8'] == \
                _hashlib.sha256(_emb_bytes8).hexdigest()[:8], \
                f"8a emb_sha8: {_fpr['emb_sha8']}"
            assert _fpr['det_bytes'] == len(_det_bytes8), \
                f"8a det_bytes: {_fpr['det_bytes']}"
            assert _fpr['emb_bytes'] == len(_emb_bytes8), \
                f"8a emb_bytes: {_fpr['emb_bytes']}"
        finally:
            _patch8(_det0, _emb0)
            _fp._fingerprint_cache = None
        # ⑧b 缓存语义：首调后覆写 det 文件内容 → 二调 sha8 不变（零重读实证；
        # 覆写后磁盘哈希必不同=反证缓存真在起作用）
        _x8, _y8 = b'x' * 512, b'y' * 512
        _p8b_ = _tmpfile8(_x8)
        try:
            _patch8(_p8b_, _p8e_)
            _sha_first = _fp.deploy_fingerprint()['det_sha8']
            assert _sha_first == _hashlib.sha256(_x8).hexdigest()[:8], \
                f'8b first sha8: {_sha_first}'
            with open(_p8b_, 'wb') as _f:
                _f.write(_y8)
            _sha_second = _fp.deploy_fingerprint()['det_sha8']
            assert _sha_second == _sha_first, \
                f'8b cache must serve first sha8, got {_sha_second}'
            assert _sha_second != _hashlib.sha256(_y8).hexdigest()[:8], \
                '8b overwritten file must NOT be re-read (cache broken?)'
        finally:
            _patch8(_det0, _emb0)
            _fp._fingerprint_cache = None
            os.unlink(_p8b_)
        # ⑧c 缓存复位先行（防 ⑧a/⑧b 残留缓存喂 None 断言假绿）→ 缺文件面：
        # 两路径指向不存在文件 → sha8/bytes 全 None 不炸，三版本与模块属性
        # 逐一相等
        _fp._fingerprint_cache = None
        _nope_d = os.path.join(_tempfile.gettempdir(), 'b5-nope-det.onnx')
        _nope_e = os.path.join(_tempfile.gettempdir(), 'b5-nope-emb.onnx')
        assert not os.path.exists(_nope_d) and not os.path.exists(_nope_e)
        try:
            _patch8(_nope_d, _nope_e)
            _fpr = _fp.deploy_fingerprint()
            assert _fpr['det_sha8'] is None, f"8c det_sha8: {_fpr['det_sha8']}"
            assert _fpr['det_bytes'] is None, \
                f"8c det_bytes: {_fpr['det_bytes']}"
            assert _fpr['emb_sha8'] is None, f"8c emb_sha8: {_fpr['emb_sha8']}"
            assert _fpr['emb_bytes'] is None, \
                f"8c emb_bytes: {_fpr['emb_bytes']}"
            assert _fpr['ort'] == _fp.ort.__version__, "8c ort version"
            assert _fpr['numpy'] == _fp.np.__version__, "8c numpy version"
            assert _fpr['pillow'] == _fp.Image.__version__, "8c pillow version"
        finally:
            _patch8(_det0, _emb0)
            _fp._fingerprint_cache = None
        # ⑧d HTTP 级 additive+缺模型不炸（本机无模型=天然用例）：GET /facez →
        # 200、旧五键逐一在、det_loaded is False、fingerprint 在场且 sha8 为
        # None+版本为真值——同时是「/facez 探针不炸」回归锚（sha8 None 断言
        # 本身抓缓存卫生失守）
        try:
            _st, _pl = _selftest_get('/facez')
            assert _st == 200, f'8d status: {_st}'
            assert _pl.get('det_loaded') is False, \
                f"8d det_loaded: {_pl.get('det_loaded')}"
            assert _pl.get('emb_loaded') is False, \
                f"8d emb_loaded: {_pl.get('emb_loaded')}"
            for _k in ('ok', 'models', 'face_calls'):
                assert _k in _pl, f'8d legacy key missing: {_k}'
            _fpr = _pl.get('fingerprint')
            assert isinstance(_fpr, dict), f'8d fingerprint: {_fpr}'
            assert _fpr.get('det_sha8') is None, \
                f"8d det_sha8 (stale cache?): {_fpr.get('det_sha8')}"
            assert _fpr.get('emb_sha8') is None, \
                f"8d emb_sha8 (stale cache?): {_fpr.get('emb_sha8')}"
            assert _fpr.get('ort'), '8d ort version missing'
            assert _fpr.get('numpy'), '8d numpy version missing'
            assert _fpr.get('pillow'), '8d pillow version missing'
        finally:
            _patch8(_det0, _emb0)
            _fp._fingerprint_cache = None
        os.unlink(_p8d_)
        os.unlink(_p8e_)
        print('[face-fc] selftest ok: body-cap + semaphore + token-digest '
              '+ http-contract(401-close/415) + exif-transpose '
              '+ draft-decode(space-freeze/echo) '
              '+ deploy-fingerprint(sha8/cache/missing) contracts',
              flush=True)
        sys.exit(0)
    srv = ThreadingHTTPServer(('0.0.0.0', PORT), Handler)
    print(f'[face-fc] listening on :{PORT}', flush=True)
    srv.serve_forever()
