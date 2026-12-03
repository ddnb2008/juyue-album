#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""长图分片嵌入纯逻辑模块（2026-10-17）。

把「比例>2:1 的图切成 K 段 ≤2:1、每段独立 512 口径嵌入、向量取均值、tags 逐段打分 per-tag 取 max」
落在纯函数模块（可离线自测），app.py 泳道只做编排。

裁决：
- 恰好 2:1 边界走单段路径不切片（`<=` 是口径字节级不变的实现锚）
- 任一切片失败=整条视觉泳道 partial（不吞错段均值）
- ≤2:1 照片原字节直传（零重编码，与旧行为字节级等价）
"""
import math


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
    k = math.ceil(long_s / short_s / max_aspect)
    seg = math.ceil(long_s / k)                    # 段长，末段取剩余（见 docstring 边界）
    out, pos = [], 0
    while pos < long_s:
        end = min(pos + seg, long_s)
        n = end - pos
        out.append((0, pos, w, n) if h >= w else (pos, 0, n, h))
        pos = end
    return out


def crop_slices(img_bytes, max_aspect=2.0):
    """按分片方案裁剪图片，返回 list[bytes]（JPEG q85）。

    ≤2:1 图原字节直传（零重编码，与旧行为字节级等价）——注意：EXIF 转置/
    draft 都不影响该分支的返回字节（decision 用的宽高比在 1/2^n 降采样与
    转置下不变）。
    >2:1 多切片路径（MINOR exif-orientation / full-res-decode，2026-11-07 批）：
    ①先 exif_transpose——旋转 JPEG 的切片取自转置后像素，方向语义与单切片
    路径（原字节、EXIF tag 完好）一致，不再因重编码丢方向 tag 分叉；
    ②draft('RGB',(2048,2048)) 解码期降采样（仅 JPEG 生效；PIL draft 语义=
    「降到仍不小于请求尺寸的最大 1/2^n」，故降采样后两维 ≥2048，仅短边
    ≥4096 的超大图实际触发，如 4096×20000 → 2048×10000 省 4× 解码内存）。
    上限取 2048 而非 app.py 的 1024：请求 1024 时窄长截图（如 1080×8000）
    会被 1/2 降采样出 540px 宽切片（嵌入输入像素减半=向量变软）；请求 2048
    则短边 <4096 的图完全不触发降采样（现实域长图逐字节保持现行为），仅
    真超大图吃到解码提速。# ponytail: 2048 静态上限，若日后切片目标口径
    变更（>512）需同批上调。
    """
    import io
    from PIL import Image, ImageOps
    im = Image.open(io.BytesIO(img_bytes))
    im.draft('RGB', (2048, 2048))                  # 解码期降采样（仅 JPEG 生效）
    im = ImageOps.exif_transpose(im)               # EXIF 方向归一（无 tag=原样）
    im = im.convert('RGB')
    w, h = im.size
    plan = plan_slices(w, h, max_aspect)
    if len(plan) == 1:
        im.close()
        return [img_bytes]          # ≤2:1 原字节直传——口径字节级不变+零重编码
    out = []
    for x, y, rw, rh in plan:
        buf = io.BytesIO()
        im.crop((x, y, x + rw, y + rh)).save(buf, format='JPEG', quality=85)
        out.append(buf.getvalue())
    im.close()
    return out


def merge_tag_scores(per_slice, topk=15):
    """合并多切片的 tag 得分：per-tag 取 max，降序截 topk。

    per_slice: list[list[[name, score], ...]]（每切片的 compute_tags 输出）
    返回: list[[name, score], ...]（降序，长度<=topk）
    """
    best = {}
    for tags in per_slice:
        for name, score in tags or []:
            if name not in best or score > best[name]:
                best[name] = score
    return [[n, best[n]] for n in sorted(best, key=best.get, reverse=True)[:topk]]
