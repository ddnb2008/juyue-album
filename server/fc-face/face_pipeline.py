#!/usr/bin/env python3
"""face_pipeline.py — Cloud face detection + alignment + r50-int8 embedding pipeline.

Ports ALREADY-VERIFIED python implementations from:
  - facelab.py (FIXED align_matrix_for_kps: slot(0,1) = -b)
  - gen_review_v7.py (oob_fraction, gradient-energy gate, PIL affine 112 crop, embed)

Models (both bundled in the package, no OSS cold-start):
  - det_10g_fp16.onnx: detection (lazy singleton, 8.5MB)
  - r50_fp16.onnx: w600k_r50 fp16 (lazy singleton, 87.2MB; int8dyn retired 2026-10-21: dynamic-int8 MLAS kernels diverge across FC host ISAs → embedding manifold collapse, fp16 routes through fp32 kernels = ISA-stable)
    2026-10-20 matrix: margin 0.635 (beats r100 fp32 0.597), 4.1x faster, RSS 224MB.
    QUInt8 is REQUIRED: QInt8 weights → ConvInteger U8S8 has no ORT CPU kernel.

Gates (2026-10-19 five-round calibration, applied BEFORE embedding):
  1. oob_fraction > 0.95 → discard
  2. gradient_energy < energy_gate_for(long_side) → discard (adaptive blur gate: lapVar * orig_side²)
  3. Triple quality gate (2026-10-21): bbox long side >= 48px (sampled space), score >= 0.55, eye_ratio >= 0.15

gate replay: 173->97 faces (humans 35/49 kept, junk 11->2, cartoon 3->2, cat 110->58)

Returns per face: bbox (orig space), score, vec (512 L2-norm), crop (112×112 JPEG base64),
eye_ratio (gate input since 2026-10-21 + display), energy (diagnostic, unit 1e6).
Root dict (additive B5 T2, no switch): orig_dims (true received-byte size, post-EXIF-
transpose) + sampled_dims + sample factor — space-anchor echo (2026-10-19 incident).
"""
import base64
import hashlib
import io
import os
import threading
import time
import numpy as np
from PIL import Image, ImageOps
import onnxruntime as ort

# ── Triple quality gate constants (2026-10-21) ──────────────────────────
# Replay anchors: .internal-notes/sdd/2026-10-21-face-quality-gate-cluster-merge/evidence/
MIN_FACE_PX = 48.0     # received-image (sampled 1280) long side; replay 173->97 faces
MIN_SCORE = 0.55
MIN_EYE_RATIO = 0.15

# ── Model paths ───────────────────────────────────────────────────────
DET_MODEL_PATH = os.environ.get('FACE_DET_PATH', os.path.join(os.path.dirname(__file__), 'det_10g_fp16.onnx'))
EMB_MODEL_PATH = os.environ.get('FACE_EMB_PATH', os.path.join(os.path.dirname(__file__), 'r50_fp16.onnx'))

# ── Lazy singletons ───────────────────────────────────────────────────
_init_lock = threading.Lock()  # 冷启动并发首批防双重构造 87MB 会话（review MINOR[race]）
_det_session = None
_rec_session = None
_det_input_name = None
_rec_input_name = None
_face_calls = 0

def _get_det_session():
    global _det_session, _det_input_name
    if _det_session is None:
        with _init_lock:  # 双检锁：竞态败者等锁后复检，不重复建会话
            if _det_session is None:
                if not os.path.exists(DET_MODEL_PATH):
                    raise RuntimeError(f'det_10g_fp16.onnx not found at {DET_MODEL_PATH}')
                _det_session = ort.InferenceSession(DET_MODEL_PATH, providers=['CPUExecutionProvider'])
                _det_input_name = _det_session.get_inputs()[0].name
    return _det_session

def _get_rec_session():
    global _rec_session, _rec_input_name
    if _rec_session is None:
        with _init_lock:  # 同一双检锁
            if _rec_session is None:
                if not os.path.exists(EMB_MODEL_PATH):
                    raise RuntimeError(f'r50_fp16.onnx not found at {EMB_MODEL_PATH}')
                _rec_session = ort.InferenceSession(EMB_MODEL_PATH, providers=['CPUExecutionProvider'])
                _rec_input_name = _rec_session.get_inputs()[0].name
    return _rec_session

# ── ArcFace template (kArcTemplate5 from face_align.dart) ─────────────
kArcTemplate5 = [
    38.2946, 51.6963,
    73.5318, 51.5014,
    56.0252, 71.7366,
    41.5493, 92.3655,
    70.7299, 92.2041,
]

def umeyama_similarity(src, dst):
    """src, dst = 10 doubles (5 points x,y). Returns [a,-b,tx,b,a,ty].
    FIX 2026-10-19: slot(0,1) is -b (antisymmetric), not +b."""
    assert len(src) == 10 and len(dst) == 10
    mx = sum(src[2*i] for i in range(5)) / 5
    my = sum(src[2*i+1] for i in range(5)) / 5
    dx = sum(dst[2*i] for i in range(5)) / 5
    dy = sum(dst[2*i+1] for i in range(5)) / 5
    numA = numB = den = 0.0
    for i in range(5):
        sx = src[2*i] - mx
        sy = src[2*i+1] - my
        ex = dst[2*i] - dx
        ey = dst[2*i+1] - dy
        numA += ex * sx + ey * sy
        numB += ey * sx - ex * sy
        den += sx * sx + sy * sy
    a = numA / den
    b = numB / den
    return [a, -b, dx - a * mx + b * my, b, a, dy - b * mx - a * my]

def align_matrix_for_kps(kps):
    """kps = 10 doubles (5 keypoints x,y in sampled space). Returns affine matrix."""
    return umeyama_similarity(kps, kArcTemplate5)

def invert2x3(m):
    """Invert 2x3 affine matrix [a,b,tx,c,d,ty]."""
    a, b, tx = m[0], m[1], m[2]
    c, d, ty = m[3], m[4], m[5]
    det = a * d - b * c
    if det == 0:
        return None
    ia = d / det
    ib = -b / det
    ic = -c / det
    id_ = a / det
    return [ia, ib, -(ia * tx + ib * ty), ic, id_, -(ic * tx + id_ * ty)]

# ── Detection pipeline (ported from facelab.py) ───────────────────────
DET_INPUT_SIZE = 640
K_STRIDES = [8, 16, 32]
K_NUM_ANCHORS = 2

def sample_size_for(w, h):
    s = 1
    while max(w, h) // (s * 2) >= 1600:
        s *= 2
    return s

def decode_sampled(img_bytes):
    """Decode image bytes → (sampled PIL, origW, origH, sample_factor).

    B5 draft 降采样解码（D1 真尺寸冻结）：头尺寸先取（lazy open，未解码像素）→
    EXIF 5/6/7/8 转置换轴修真尺寸 → sample_size_for(真尺寸) → draft('RGB', 头尺寸//s)
    交给 libjpeg 解码器内降采样（>3200px 输入省 4-16× 解码内存/CPU）→ exif_transpose
    → resize 到 真尺寸//s。origW/origH 恒=接收字节真尺寸（转正后），下游 sw/sh、
    fx/fy、bbox_orig、energy 的空间语义与旧全量解码逐位同构——任何跳过真尺寸冻结的
    写法（draft 后取 img.size 当 orig）会让 orig 吃进缩小尺寸 → bbox 空间移位 =
    2026-10-19 采样空间事故同类；/face 响应回显 orig_dims/sampled_dims/sample 供
    线上当场抓此类漂移。

    draft 无操作条件：长边 <3200px 时 sample=1，draft 目标=原尺寸 → 解码器不缩
    （sample=1 全域与旧路径字节级一致，≤1280 中图常规生产链恒走此域）；
    >3200px 时解码器以 2 的幂降采样（缩小后 ≥ 目标取最小降幅），像素为解码器内
    重采样、与旧「全解码后 BILINEAR」有像素级差异——已知取舍（检出框/分数可能
    微移），不设像素等价契约，空间语义由 dims 冻结保证。

    EXIF 转正先行（review MINOR[exif]）：90° 侧存照片（EXIF 6/8，竖拍极常见）
    按显示方向进检测——SCRFD 对横置人脸召回下降；下游 bbox/crop/kps 全部
    从这张转正图派生，坐标链仍自洽。Pillow 不认的格式（HEIC/AVIF）在此抛
    UnidentifiedImageError → app.py 回 415。
    """
    img = Image.open(io.BytesIO(img_bytes))
    hdrW, hdrH = img.size
    orientation = img.getexif().get(274)
    origW, origH = (hdrH, hdrW) if orientation in (5, 6, 7, 8) else (hdrW, hdrH)
    sample = sample_size_for(origW, origH)
    img.draft('RGB', (hdrW // sample, hdrH // sample))
    img = ImageOps.exif_transpose(img)
    sampled = img.resize((origW // sample, origH // sample), Image.BILINEAR)
    return sampled, origW, origH, sample

def letterbox640(src_img):
    """Resize to fit 640×640 with letterbox padding."""
    w, h = src_img.size
    ratio = h / w
    model_ratio = 1.0
    if ratio > model_ratio:
        new_h = DET_INPUT_SIZE
        new_w = int(new_h / ratio)
    else:
        new_w = DET_INPUT_SIZE
        new_h = int(new_w * ratio)
    resized = src_img.resize((new_w, new_h), Image.BILINEAR)
    canvas = Image.new('RGB', (DET_INPUT_SIZE, DET_INPUT_SIZE), (0, 0, 0))
    canvas.paste(resized, (0, 0))
    det_scale = new_h / h
    return canvas, det_scale

def to_chw_float(img, mean=127.5, std=128.0):
    """PIL → CHW float32 tensor normalized."""
    arr = np.array(img, dtype=np.float32)
    arr = (arr - mean) / std
    return arr.transpose(2, 0, 1).flatten().astype(np.float32)

def decode_scrfd(outs, input_size, det_scale, det_thresh=0.5, nms_thresh=0.4):
    """Decode SCRFD model outputs → list of face dicts (bbox, score, kps in sampled space)."""
    assert len(outs) == 9
    candidates = []
    for level in range(3):
        stride = K_STRIDES[level]
        scores = outs[level].flatten()
        bbox = outs[3 + level].flatten()
        kps = outs[6 + level].flatten()
        grid = input_size // stride
        n = grid * grid * K_NUM_ANCHORS
        assert len(scores) == n
        for row in range(grid):
            for col in range(grid):
                for a in range(K_NUM_ANCHORS):
                    flat = (row * grid + col) * K_NUM_ANCHORS + a
                    s = float(scores[flat])
                    if s < det_thresh:
                        continue
                    cx = col * stride
                    cy = row * stride
                    b = flat * 4
                    x1 = cx - bbox[b] * stride
                    y1 = cy - bbox[b+1] * stride
                    x2 = cx + bbox[b+2] * stride
                    y2 = cy + bbox[b+3] * stride
                    if x2 <= x1 or y2 <= y1:
                        continue
                    k = flat * 10
                    kp = []
                    for i in range(10):
                        kp.append(((cx if i % 2 == 0 else cy) + kps[k+i] * stride))
                    candidates.append({
                        'x1': x1 / det_scale, 'y1': y1 / det_scale,
                        'x2': x2 / det_scale, 'y2': y2 / det_scale,
                        'score': s, 'kps': [v / det_scale for v in kp]
                    })
    candidates.sort(key=lambda c: -c['score'])
    keep = []
    suppressed = [False] * len(candidates)
    for i in range(len(candidates)):
        if suppressed[i]:
            continue
        keep.append(candidates[i])
        for j in range(i+1, len(candidates)):
            if suppressed[j]:
                continue
            if _iou(candidates[i], candidates[j]) > nms_thresh:
                suppressed[j] = True
    return keep

def _iou(a, b):
    ix1 = max(a['x1'], b['x1'])
    iy1 = max(a['y1'], b['y1'])
    ix2 = min(a['x2'], b['x2'])
    iy2 = min(a['y2'], b['y2'])
    iw = ix2 - ix1
    ih = iy2 - iy1
    if iw <= 0 or ih <= 0:
        return 0
    inter = iw * ih
    areaA = (a['x2']-a['x1']) * (a['y2']-a['y1'])
    areaB = (b['x2']-b['x1']) * (b['y2']-b['y1'])
    return inter / (areaA + areaB - inter)

# ── Gates (ported from gen_review_v7.py) ──────────────────────────────
def oob_fraction(kps, w, h):
    """Fraction of 112×112 grid mapping outside sampled image bounds."""
    m = align_matrix_for_kps(list(kps))
    inv = invert2x3(list(m))
    if inv is None:
        return 1.0
    xs = np.arange(112)
    ys = np.arange(112)
    gx, gy = np.meshgrid(xs, ys)
    sx = inv[0]*gx + inv[1]*gy + inv[2]
    sy = inv[3]*gx + inv[4]*gy + inv[5]
    oob = ((sx < 0) | (sx > w-1) | (sy < 0) | (sy > h-1)).mean()
    return float(oob)

def energy_gate_for(long_side):
    """Adaptive energy gate: 160000.0 * (long_side / 1280.0) ** 2.

    Anchors:
      - 1280 → 160000 (calibration exact, see c-calib/CALIB-1280.md: GO@1280 median energy)
      - 3200 → 1000000 (matches legacy 1.0M regime)
      - No upper cap (4096 → 1.64M, acceptable).
    """
    return 160000.0 * (long_side / 1280.0) ** 2

def gradient_energy(sampled_img, bbox, origW, origH, sampledW, sampledH):
    """Gradient energy = lapVar(crop) * orig_side². Blur gate threshold = energy_gate_for(long_side) (adaptive)."""
    fx = origW / sampledW
    fy = origH / sampledH
    side = ((bbox['x2'] - bbox['x1']) * fx * (bbox['y2'] - bbox['y1']) * fy) ** 0.5
    x1 = max(0, bbox['x1'])
    y1 = max(0, bbox['y1'])
    x2 = min(sampledW, bbox['x2'])
    y2 = min(sampledH, bbox['y2'])
    box = sampled_img.convert('L').crop((x1, y1, x2, y2))
    a = np.asarray(box, dtype=np.float64)
    if a.size == 0:
        return 0.0
    lap = (np.roll(a,1,0) + np.roll(a,-1,0) + np.roll(a,1,1) + np.roll(a,-1,1) - 4*a)
    if lap.shape[0] > 4 and lap.shape[1] > 4:
        lap = lap[2:-2, 2:-2]
    energy = float(lap.var()) * side**2
    return energy

def eye_ratio(kps, bbox):
    """Eye distance / bbox width (display filter, not a gate)."""
    fw = bbox['x2'] - bbox['x1']
    if fw <= 0:
        return 0.0
    eye_d = ((kps[2] - kps[0])**2 + (kps[3] - kps[1])**2) ** 0.5
    return eye_d / fw

def _quality_gate(w, h, score, er):
    """Triple gate: bbox long side (sampled space), det score, eye ratio."""
    if max(w, h) < MIN_FACE_PX:
        return False
    if score < MIN_SCORE:
        return False
    if er < MIN_EYE_RATIO:
        return False
    return True

# ── Embedding (r50 int8) ──────────────────────────────────────────────
def embed_crop(sampled_img, matrix):
    """Warp 112×112 via inverse matrix, embed with r50-int8, return (vec, crop_jpeg_bytes)."""
    inv = invert2x3(list(matrix))
    if inv is None:
        return None, None
    crop = sampled_img.convert('RGB').transform((112, 112), Image.AFFINE, tuple(inv), resample=Image.BILINEAR)
    buf = io.BytesIO()
    crop.save(buf, format='JPEG', quality=85)
    crop_bytes = buf.getvalue()
    x = (np.asarray(crop, dtype=np.float32) - 127.5) / 128.0
    x = x.transpose(2, 0, 1)[None]
    rec_session = _get_rec_session()
    out = rec_session.run(None, {_rec_input_name: x})[0][0].astype(np.float64)
    norm = np.linalg.norm(out)
    if norm > 0:
        out = out / norm
    return out.astype(np.float32), crop_bytes

# ── Main pipeline ─────────────────────────────────────────────────────
def detect_faces(img_bytes):
    """Detect faces in image bytes. Returns list of face dicts (bbox, score, kps in sampled space)."""
    sampled, origW, origH, sample = decode_sampled(img_bytes)
    sw, sh = sampled.size
    canvas, det_scale = letterbox640(sampled)
    tensor_data = to_chw_float(canvas, 127.5, 128.0)
    input_tensor = tensor_data.reshape(1, 3, DET_INPUT_SIZE, DET_INPUT_SIZE)
    det_session = _get_det_session()
    det_out = det_session.run(None, {_det_input_name: input_tensor})
    faces = decode_scrfd(det_out, DET_INPUT_SIZE, det_scale)
    return faces, sampled, origW, origH, sw, sh, sample

def face_pipeline(img_bytes):
    """Full pipeline: detect → gates → embed → return response dict."""
    global _face_calls
    t0 = time.time()
    _face_calls += 1
    faces, sampled, origW, origH, sw, sh, sample = detect_faces(img_bytes)
    fx = origW / sw
    fy = origH / sh
    results = []
    for face in faces:
        kps = face['kps']
        oob = oob_fraction(kps, sw, sh)
        if oob > 0.95:
            continue
        energy = gradient_energy(sampled, face, origW, origH, sw, sh)
        long_side = origW if origW >= origH else origH
        if energy < energy_gate_for(long_side):
            continue
        er = eye_ratio(kps, face)
        if not _quality_gate(face['x2'] - face['x1'], face['y2'] - face['y1'], face['score'], er):
            continue
        matrix = align_matrix_for_kps(kps)
        vec, crop_bytes = embed_crop(sampled, matrix)
        if vec is None:
            continue
        bbox_orig = [face['x1']*fx, face['y1']*fy, face['x2']*fx, face['y2']*fy]
        results.append({
            'bbox': bbox_orig,
            'score': face['score'],
            'vec': vec.tolist(),
            'crop': base64.b64encode(crop_bytes).decode('ascii'),
            'eye_ratio': er,
            'energy': energy / 1e6,
        })
    elapsed_ms = int((time.time() - t0) * 1000)
    return {
        'faces': results, 'elapsed_ms': elapsed_ms,
        # B5 T2 尺寸回显（恒回无开关）：2026-10-19 坐标事故（bbox 被标「原图空间」
        # 实为采样空间）的协议级回归锚——客户端/对拍侧 max(bbox)≤orig_dims 即可
        # 当场抓空间错位；消费面 additive（App _parseFaces / enrich face_lane 单键
        # 透传 / 缓存白名单三层静默忽略）。
        'orig_dims': [origW, origH],
        'sampled_dims': [sw, sh],
        'sample': sample,
    }

def get_face_calls():
    """Return total /face calls count."""
    return _face_calls

# ── B5 T3 部署指纹（/facez additive 键，D3 成本分档）─────────────────
_fingerprint_cache = None

def deploy_fingerprint():
    """Deploy fingerprint: model sha8 + byte counts + lib versions.

    det/emb 两路径分块（1MB）流式 sha256 取前 8 hex + os.path.getsize；
    缺文件 → *_sha8/*_bytes=None 不炸（半部署/换包漏传在 GET 通道当场现形）；
    ort/numpy/pillow 三版本直读模块属性（:29-33 已模块级 import，零新依赖）。
    结果入模块缓存：进程生命期只算一次（首调 ~95.7MB 分块流式 <1s，此后零
    重读——GET 路径绝不做每请求全文件哈希）。不加锁：并发首击可能双算一次，
    幂等只读无害。
    """
    global _fingerprint_cache
    if _fingerprint_cache is not None:
        return _fingerprint_cache
    fp = {}
    for key, path in (('det', DET_MODEL_PATH), ('emb', EMB_MODEL_PATH)):
        try:
            h = hashlib.sha256()
            with open(path, 'rb') as f:
                while True:
                    chunk = f.read(1024 * 1024)
                    if not chunk:
                        break
                    h.update(chunk)
            fp[key + '_sha8'] = h.hexdigest()[:8]
            fp[key + '_bytes'] = os.path.getsize(path)
        except OSError:
            fp[key + '_sha8'] = None
            fp[key + '_bytes'] = None
    fp['ort'] = ort.__version__
    fp['numpy'] = np.__version__
    fp['pillow'] = Image.__version__
    _fingerprint_cache = fp
    return fp
