# -*- coding: utf-8 -*-
# PP-OCRv6 small ONNX (C++ aligned: BGR, floor32, QUAD crop, recW formula)
import io
import math

import numpy as np
import onnxruntime as ort
from PIL import Image
from shapely.geometry import Polygon

DET_MAX_SIDE = 960
DET_DB_THRESH = 0.2
DET_DB_BOX_THRESH = 0.45  # medium yml 口径（small 是 0.4）
DET_DB_UNCLIP = 1.4
REC_H = 48
MAX_REC_W = 3200
MEAN = np.array([0.485, 0.456, 0.406], dtype=np.float32)
STD = np.array([0.229, 0.224, 0.225], dtype=np.float32)
# 2026-11-07 复审 MINOR（decompression bomb）：PIL 默认 ~89.5M 像素闸太松
# （1 亿~1.7 亿像素图可正常解码 → 数百 MB RAM，小规格 FC 实例 OOM=实例死）；
# 收到 20M（>40M 硬错 → BadImage → 400），20M~40M 之间仅 warning 照常解码。
Image.MAX_IMAGE_PIXELS = 20_000_000


class BadImage(ValueError):
    """不可解码/超限图片（含 PIL DecompressionBombError）——
    调用方映射 400（客户端错误），区别于 502 内部错误。"""


def _open_image(img_bytes):
    """open + 立即解码：坏图/截断图/超限图在此浮出（而非 det 阶段），
    统一抛 BadImage 给 do_POST 映射 400。"""
    try:
        img = Image.open(io.BytesIO(img_bytes))
        img.load()
        return img
    except Exception as e:
        raise BadImage('undecodable image: %s' % str(e)[:120])


def _label_components(mask):
    h, w = mask.shape
    labels = np.zeros((h, w), dtype=np.int32)
    cur = 0
    from collections import deque
    for y0 in range(h):
        row = mask[y0]
        for x0 in np.where(row & (labels[y0] == 0))[0]:
            x0 = int(x0)
            if labels[y0, x0] != 0:
                continue
            cur += 1
            q = deque([(y0, x0)])
            labels[y0, x0] = cur
            while q:
                cy, cx = q.popleft()
                for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                    ny, nx = cy + dy, cx + dx
                    if 0 <= ny < h and 0 <= nx < w and mask[ny, nx] and labels[ny, nx] == 0:
                        labels[ny, nx] = cur
                        q.append((ny, nx))
    return labels, cur


def sort_reading_order(items):
    """阅读序排序（2026-11-07 T1 批，纯后处理、零可调参数、确定性稳定）：
    ① 行簇 =「垂直重叠>0」的传递闭包（min(y1a,y1b) > max(y0a,y0b) 逐对判定，链式合并）；
    ② 簇间按簇内最小 y0 升序；③ 簇内按 (x0, 原始序号) 升序（x 并列保光栅原序）。
    机理：单栏图链式合并成一簇→簇内 x 相同→输出=原始光栅序（逐位不变）；
    双列/多栏截图→每行左右块同簇→行主序；错落气泡/题注→显式几何序。
    已知取舍：文档型真分栏（左右栏整文、栏内逐行块不互叠）得行主序而非栏主序；
    竖排右→左阅读序不做——均属「简单多栏」边界外。
    ponytail: 逐对 O(n²) 归簇，密集文本图数百块 ~10ms 量级，够用；
    真要更大再换扫描线。"""
    if len(items) < 2:
        return list(items)
    boxes = [(min(p[0] for p in it['pts']), min(p[1] for p in it['pts']),
              max(p[1] for p in it['pts'])) for it in items]
    parent = list(range(len(items)))

    def _find(a):
        while parent[a] != a:
            parent[a] = parent[parent[a]]
            a = parent[a]
        return a

    for a in range(len(items)):
        ya0, ya1 = boxes[a][1], boxes[a][2]
        for b in range(a + 1, len(items)):
            yb0, yb1 = boxes[b][1], boxes[b][2]
            if min(ya1, yb1) > max(ya0, yb0):
                ra, rb = _find(a), _find(b)
                if ra != rb:
                    parent[rb] = ra
    clusters = {}
    for i in range(len(items)):
        clusters.setdefault(_find(i), []).append(i)
    order = []
    for root in sorted(clusters, key=lambda r: min(boxes[i][1] for i in clusters[r])):
        order.extend(sorted(clusters[root], key=lambda i: (boxes[i][0], i)))
    return [items[i] for i in order]


def _order_quad(pts):
    p = np.asarray(pts, dtype=np.float32)[:4]
    cen = p.mean(axis=0)
    ang = np.arctan2(p[:, 1] - cen[1], p[:, 0] - cen[0])
    order = np.argsort(ang)
    q = p[order]
    top2, bot2 = q[:2], q[2:]
    tl = top2[np.argmin(top2[:, 0])]
    tr = top2[np.argmax(top2[:, 0])]
    bl = bot2[np.argmin(bot2[:, 0])]
    br = bot2[np.argmax(bot2[:, 0])]
    return tl, tr, br, bl


class OcrEngine:
    def __init__(self, det_path, rec_path, keys_path, threads=2):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.det = ort.InferenceSession(det_path, so, providers=['CPUExecutionProvider'])
        self.rec = ort.InferenceSession(rec_path, so, providers=['CPUExecutionProvider'])
        with open(keys_path, 'r', encoding='utf-8') as f:
            self.keys = [line.rstrip('\n') for line in f]
        # box_thresh 按模型自适应：medium(yml 0.45) / small(实测口径 0.4)
        self.box_thresh = 0.4 if 'det.onnx' in det_path else 0.45

    def _det_input(self, img):
        w, h = img.size
        ratio = min(DET_MAX_SIDE / max(w, h), 1.0)
        nw, nh = int(w * ratio), int(h * ratio)
        nw32 = max(32, (nw // 32) * 32)
        nh32 = max(32, (nh // 32) * 32)
        r = img.resize((nw32, nh32), Image.BILINEAR)
        arr = np.asarray(r.convert('RGB'), dtype=np.float32)[:, :, ::-1] / 255.0
        arr = (arr - MEAN) / STD
        arr = arr.transpose(2, 0, 1)[np.newaxis]
        return np.ascontiguousarray(arr), (w, h), (nw32, nh32)

    def _rec_input(self, crop):
        w, h = crop.size
        if h <= 0 or w <= 0:
            w, h = 1, 1
        wh_ratio = w / h
        img_w = min(MAX_REC_W, max(320, int(REC_H * max(320.0 / REC_H, wh_ratio))))
        resize_w = min(int(math.ceil(REC_H * (w / h))), img_w)
        resize_w = max(resize_w, 8)
        arr = np.asarray(
            crop.resize((resize_w, REC_H), Image.LANCZOS).convert('RGB'),
            dtype=np.float32)[:, :, ::-1]
        arr = (arr / 255.0 - 0.5) * 2.0
        pad = img_w - resize_w
        if pad > 0:
            arr = np.pad(arr, ((0, 0), (0, pad), (0, 0)), constant_values=0.0)
        arr = arr.transpose(2, 0, 1)[np.newaxis]
        return np.ascontiguousarray(arr), img_w

    def _ctc_decode(self, probs):
        idx = probs.argmax(axis=-1)
        maxp = probs.max(axis=-1)
        out, prev = [], 0
        confs = []
        for t, i in enumerate(idx):
            if i != prev and i != 0:
                if i <= len(self.keys):
                    out.append(self.keys[i - 1])
                    confs.append(float(maxp[t]))  # 只收解码命中步
            prev = i
        return ''.join(out), confs

    def _rec_pass(self, crop):
        """单次 rec：输入构造 + 推理 + CTC 解码。"""
        xin, _rw = self._rec_input(crop)
        rec_out = self.rec.run(None, {self.rec.get_inputs()[0].name: xin})[0][0]
        text, confs = self._ctc_decode(rec_out)
        # conf 只对解码命中步求均值（PaddleOCR 参考口径；2026-11-07 复审 MAJOR-2）：
        # 右侧零填充步 blank≈1.0，算进均值会把短行分数虚抬到 ~0.99
        return text, (float(sum(confs) / len(confs)) if confs else 0.0)

    def _rec_line(self, crop):
        """一行裁片的 rec 入口（2026-11-07 复审 MINOR：竖排/斜行不再乱码）。
        det 角度排序对斜行会把裁片转 ±90°（实测任意>5°倾角即触发，非仅 >45°）：
        竖向裁片（高>宽）双旋转各跑一次、按 rec 分数取优——方向由分数裁决，
        免推几何符号。横向裁片单发直过（与旧口径零差异）。
        ponytail: 近 45° 倾角内容斜置的方裁片无法用 90° 旋转纠正，照旧直过
        （升级路径=改用 minAreaRect 角度做任意角旋转裁剪）。"""
        if crop.size[1] > crop.size[0]:
            best = ('', 0.0)
            for rot in (crop.transpose(Image.ROTATE_90),
                        crop.transpose(Image.ROTATE_270)):
                text, conf = self._rec_pass(rot)
                if conf > best[1]:
                    best = (text, conf)
            return best
        return self._rec_pass(crop)

    def recognize(self, img_bytes):
        img = _open_image(img_bytes)
        if img.mode != 'RGB':
            img = img.convert('RGB')
        W, H = img.size
        x, (ow, oh), (nw32, nh32) = self._det_input(img)
        prob = self.det.run(None, {self.det.get_inputs()[0].name: x})[0][0, 0]
        bitmap = (prob > DET_DB_THRESH)
        labeled, n = _label_components(bitmap)
        sx = ow / nw32
        sy = oh / nh32
        results = []
        for i in range(1, n + 1):
            ys, xs = np.where(labeled == i)
            if len(xs) < 4:
                continue
            pts = np.stack([xs, ys], axis=1).astype(np.float32)
            poly = Polygon(pts).convex_hull
            if poly.is_empty or poly.area <= 0:
                continue
            length = poly.exterior.length
            if length <= 0:
                continue
            d = poly.area * DET_DB_UNCLIP / length
            poly2 = poly.buffer(d)
            if poly2.is_empty:
                continue
            rect = poly2.minimum_rotated_rectangle
            coords = np.array(rect.exterior.coords)[:4]
            xmin = max(int(np.floor(coords[:, 0].min())), 0)
            xmax = min(int(np.ceil(coords[:, 0].max())), prob.shape[1] - 1)
            ymin = max(int(np.floor(coords[:, 1].min())), 0)
            ymax = min(int(np.ceil(coords[:, 1].max())), prob.shape[0] - 1)
            if xmax <= xmin or ymax <= ymin:
                continue
            region = prob[ymin:ymax + 1, xmin:xmax + 1]
            m = (labeled[ymin:ymax + 1, xmin:xmax + 1] == i)
            score = float(region[m].mean()) if m.any() else 0.0
            if score < self.box_thresh:
                continue
            results.append((coords * [sx, sy], score))
        if not results:
            return []
        crops = []
        for pts, _ in results:
            try:
                tl, tr, br, bl = _order_quad(pts)
                crop_w = max(2, min(MAX_REC_W, int(np.linalg.norm(tr - tl))))
                crop_h = max(2, int(np.linalg.norm(bl - tl)))
                quad = (tl[0], tl[1], bl[0], bl[1], br[0], br[1], tr[0], tr[1])
                crops.append(img.transform(
                    (crop_w, crop_h), Image.QUAD, quad, Image.BILINEAR))
            except Exception:
                crops.append(None)
        out = []
        for (pts, dscore), crop in zip(results, crops):
            if crop is None:
                continue
            text, conf = self._rec_line(crop)
            if text:
                out.append({'text': text, 'score': conf, 'pts': pts.tolist()})
        return sort_reading_order(out)