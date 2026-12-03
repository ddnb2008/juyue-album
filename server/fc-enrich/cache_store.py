#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""enrich FC 的 sha→结果 缓存层（2026-10-16，纯标准库版）。

app.py 把它当纯函数用：lookup(sha, dims, lanes) → dict|None；
store(sha, data, partial, lanes) → 无返回；diagnose() → /cachez 诊断 dict。
所有 OSS 故障一律 fail-open（返回
None / 只记日志 / 存 last_error），绝不影响 enrich 主链。

零第三方依赖：仅标准库（hashlib/hmac/urllib/json/os/time/socket/datetime）。
OSS 操作走两条签名 REST 调用（GetObject/PutObject），不做任何 pip 依赖，
FC 部署只需带上本文件。

签名：Aliyun OSS Signature Version 4（OSS4-HMAC-SHA256）。算法与官方 SDK
（aliyun-oss-python-sdk oss2/auth.py ProviderAuthV4、aliyun-oss-go-sdk
oss/auth.go getSignedStrV4）逐条对齐，并以 Go SDK 单测的固定 AK/SK 实例
做过期望签名核对（见 selftest.py 的 worked-example 用例）。

配置（环境变量）：
  OSS_BUCKET / OSS_ENDPOINT            对象存储桶与内网 endpoint（缺 → 停用）
  ALIBABA_CLOUD_ACCESS_KEY_ID          必填（缺 → 停用）
  ALIBABA_CLOUD_ACCESS_KEY_SECRET      必填（缺 → 停用）
  Token（可选，两种名任一，缺省=静态 AK 模式）：
    ALIBABA_CLOUD_ACCESS_KEY_SECURITY_TOKEN 或 ALIBABA_CLOUD_SECURITY_TOKEN
  凭证每调用读取 → STS 轮换自动生效。
键格式：{CACHE_MV}/{lanes}/{sha256}.json（标准存储，普通 GetObject/PutObject）。
lanes=请求泳道开关两位（'1'开'0'关，如 11=emb_ocr+emb_vis 全开）：泳道组合
不同的请求各占独立对象，关泳道存档（vec=None）绝无可能被全量请求当 hit 命中
（防毒化）。旧版 {CACHE_MV}/{sha256}.json 条目对新查询自然 miss（孤儿不读取）。
"""
import hashlib
import hmac
import json
import os
import socket
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

# 缓存版本前缀：v2=长图分片口径（2026-10-17），与分片逻辑同批上线。
# 换 OCR/embedding 模型、或 tag 资产(npy)重生成时翻版本，旧前缀下的条目自然失效。
CACHE_MV = 'v3'

# 缓存条目必填字段（与 app.py 响应 dict 完全同构）。
_REQUIRED = {'ok', 'photo_id', 'ocr_vec', 'visual_vec', 'partial'}
# tags 条目上限：与 app.py 的 TAG_TOPK 同 env 真值源（MINOR tag-topk-coupling，
# 2026-11-07 批合一）——env TAG_TOPK 调大时写入条目与读取端 schema 同步放宽，
# 不再出现「写入 K>15 条 → 读取端恒拒 → 缓存永久 miss+重写空转」。
_MAX_TAGS = int(os.environ.get('TAG_TOPK', '15'))
_BODY_LIMIT = 16 * 1024 * 1024   # GET 最大读取字节（防超大对象）
_OP_TIMEOUT_S = 3                # connect/read 各 ~3s，防 OSS 抖动拖死主链
_PROBE_KEY = '__cachez__.json'   # /cachez 探针对象（每次覆写，不累积）

_disabled_logged = False   # 停用态只记一条日志（防每请求刷屏）
_last_error = None         # 最近一次缓存故障（404 干净 miss 不算）；last 胜


def _log(msg):
    print(f'[cache] {msg}', flush=True)


def _log_disabled_once(msg):
    """停用原因进程内最多打一条：env 配置滞后部署时，否则每次请求都刷屏。
    非正确性关口，容许良性竞态，故只做 check-then-set。"""
    global _disabled_logged
    if _disabled_logged:
        return
    _disabled_logged = True
    _log(msg)


def _set_error(msg):
    """记录最近一次缓存故障（供 /cachez 的 last_error 用）。last 胜，不清空。"""
    global _last_error
    _last_error = msg


def get_last_error():
    return _last_error


def is_transient_400(e):
    """MaaS 偶发以 400 回服务端内部异常（2026-10-17 实证
    "get feature error: …" 按请求随机、内容无关）。签名命中视同
    瞬态，供调用方走既有退避重试；其余 4xx 是真参数错误不重试。
    e: urllib.error.HTTPError。body 已被读也安全（读失败→False）。"""
    if getattr(e, 'code', None) != 400:
        return False
    try:
        body = e.read().decode('utf-8', 'replace')
    except Exception:
        return False
    return 'get feature error' in body


# ---------------- 传输层（可注入，便于 selftest 无网络） ----------------

def _urllib_transport(request, timeout):
    """默认传输：urlopen 一层封装。返回 (status:int, headers:dict, body:bytes)。

    HTTPError（4xx/5xx）→ **抛 RuntimeError**，消息带 OSS 错误体（
    `status=<code> body=<snippet>`，snippet≈400 字符）——让 probe err / GET
    miss 日志 / last_error 都能带上 OSS 的错误 XML（Code/Message），供根因定位。
    URLError/socket.timeout/OSError（网络/超时）→ (0, {}, 错误文本)；status=0
    是「传输失败」哨兵，调用方一律当 miss。headers 键统一小写。"""
    try:
        with urllib.request.urlopen(request, timeout=timeout) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read()
    except urllib.error.HTTPError as e:
        snippet = e.read().decode('utf-8', errors='replace').strip()[:400]
        err = RuntimeError(f'status={e.code} body={snippet}')
        err.status = e.code   # 供调用方区分 404 干净 miss 与其他 HTTP 错误
        raise err
    except (urllib.error.URLError, socket.timeout, TimeoutError, OSError) as e:
        return 0, {}, str(e).encode('utf-8', 'replace')


_TRANSPORT = _urllib_transport   # 模块级；selftest 用 _set_transport 替换


def _set_transport(fn):
    """替换传输实现（仅测试用；fn=None 复位为默认 urlopen 传输）。"""
    global _TRANSPORT
    _TRANSPORT = fn or _urllib_transport


# ---------------- 配置 / 凭证 ----------------

def _region_from_endpoint(endpoint):
    """从 endpoint host 抠 region：oss-cn-shanghai-internal.aliyuncs.com →
    cn-shanghai。解析失败返回 None（→ 配置错误 → 缓存停用）。"""
    host = (endpoint or '').strip()
    for p in ('https://', 'http://'):
        if host.startswith(p):
            host = host[len(p):]
    host = host.split('/')[0].strip()
    label = host.split('.')[0]
    if not label.startswith('oss-'):
        return None
    region = label[len('oss-'):]
    if region.endswith('-internal'):
        region = region[:-len('-internal')]
    return region or None


def _resolve_config():
    """读 env 组装配置。返回 (cfg|None, reason|None)。

    停用（返回 None + 原因）：OSS_BUCKET 缺、OSS_ENDPOINT 缺、region 不可解析、
    或 AK/Secret 缺任一。**Token 可选**：缺省=静态 AK 模式（长期密钥无 token，
    或不加 x-oss-security-token 头）；两种 env 名都认：
    ALIBABA_CLOUD_ACCESS_KEY_SECURITY_TOKEN（FC 常规注入名）或
    ALIBABA_CLOUD_SECURITY_TOKEN（短名回退）。每调用读取 → STS 轮换自动生效。"""
    bucket = os.environ.get('OSS_BUCKET', '')
    endpoint = os.environ.get('OSS_ENDPOINT', '')
    ak = os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_ID', '')
    sk = os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_SECRET', '')
    tok = (os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_SECURITY_TOKEN', '')
           or os.environ.get('ALIBABA_CLOUD_SECURITY_TOKEN', ''))
    if not bucket:
        return None, 'OSS_BUCKET missing'
    if not endpoint:
        return None, 'OSS_ENDPOINT missing'
    region = _region_from_endpoint(endpoint)
    if not region:
        return None, f'region unparseable from OSS_ENDPOINT ({endpoint})'
    if not (ak and sk):
        missing = [n for n, v in (('ALIBABA_CLOUD_ACCESS_KEY_ID', ak),
                                  ('ALIBABA_CLOUD_ACCESS_KEY_SECRET', sk))
                   if not v]
        return None, 'creds missing: ' + ','.join(missing)
    return {'bucket': bucket, 'endpoint': endpoint, 'region': region,
            'ak': ak, 'sk': sk, 'tok': tok}, None


# ---------------- V4 签名 ----------------

def _v4_encode(s, keep_slash):
    """OSS V4 URI 编码：未保留字符以外全部 %XX（大写）。keep_slash=True 时 / 不编码。
    非 ASCII 按 UTF-8 字节序编码（MINOR v4-encode-nonascii-latent，2026-11-07
    批修）——旧实现按 codepoint %XX，ord>255 会吐出 >FF 的非法编码=签名失配
    潜伏 bug。现役键全 ASCII（{mv}/{lanes}/{sha}.json），输出与旧实现逐字节一致。"""
    out = []
    for b in s.encode('utf-8'):
        c = chr(b)
        if ('A' <= c <= 'Z') or ('a' <= c <= 'z') or ('0' <= c <= '9') \
                or c in ('_', '-', '~', '.') or (c == '/' and keep_slash):
            out.append(c)
        else:
            out.append('%{0:02X}'.format(b))
    return ''.join(out)


def _hmac(key, msg):
    return hmac.new(key, msg.encode('utf-8') if isinstance(msg, str) else msg,
                    hashlib.sha256).digest()


def _signing_key(secret, date, region, product='oss'):
    """HMAC 链：(secret,'aliyun_v4'+date) → region → 'oss' → 'aliyun_v4_request'。"""
    k = _hmac(('aliyun_v4' + secret).encode('utf-8'), date)
    k = _hmac(k, region)
    k = _hmac(k, product)
    return _hmac(k, 'aliyun_v4_request')


def _canonical_uri(bucket, key):
    """canonical URI = /{bucket}/{key}（/ 不转义，其余按 OSS 规则编码）。"""
    return '/' + bucket + '/' + _v4_encode(key, True)


def _collect_canon_headers(headers):
    """参与签名的头：小写后以 x-oss- 开头，或 content-type/content-md5。"""
    out = {}
    for k, v in headers.items():
        lk = k.lower()
        if lk.startswith('x-oss-') or lk in ('content-type', 'content-md5'):
            out[lk] = v
    return out


def _authorization(method, resource, canon_headers, additional_list, payload_hash,
                   ts, ak, sk, region, product='oss'):
    """生成 Authorization 头值。resource 可含 '?子资源'（本服务不用查询串）。"""
    pos = resource.rfind('?')
    if pos != -1:
        path, sub = resource[:pos], resource[pos + 1:]
    else:
        path, sub = resource, ''
    ch = ''.join(k + ':' + canon_headers[k] + '\n' for k in sorted(canon_headers))
    add = ';'.join(sorted(additional_list or []))
    canonical_request = (method + '\n' + path + '\n' + sub + '\n' + ch + '\n'
                         + add + '\n' + payload_hash)
    date = ts[:8]
    scope = f'{date}/{region}/{product}/aliyun_v4_request'
    string_to_sign = ('OSS4-HMAC-SHA256\n' + ts + '\n' + scope + '\n'
                      + hashlib.sha256(canonical_request.encode('utf-8')).hexdigest())
    sig = hmac.new(_signing_key(sk, date, region, product),
                   string_to_sign.encode('utf-8'), hashlib.sha256).hexdigest()
    auth = f'OSS4-HMAC-SHA256 Credential={ak}/{scope}'
    if add:
        auth += f',AdditionalHeaders={add}'
    auth += f',Signature={sig}'
    return auth


def _oss_request(cfg, method, key, body, content_type):
    """组 URL+签名+发请求。返回 (status, headers, body)。传输异常向上抛，由调用方兜。

    payload_hash 恒为字面量 'UNSIGNED-PAYLOAD'——OSS V4 的 x-oss-content-sha256
    头**只接受**该字面量，传真实 sha256 hex 会返回 400 InvalidArgument
    （2026-10-17 真机实测确认）。该值同时进入 canonical request 的 payload-hash
    行与请求头，一处赋值两处生效。
    """
    ts = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    url = 'https://{0}.{1}/{2}'.format(cfg['bucket'],
                                      cfg['endpoint'].split('//')[-1].strip('/'),
                                      _v4_encode(key, True))
    payload_hash = 'UNSIGNED-PAYLOAD'
    headers = {'x-oss-date': ts, 'x-oss-content-sha256': payload_hash}
    # Token 仅在存在时加入：缺省=静态 AK 模式，绝不发空的 x-oss-security-token
    # （且因此不进签名集）。
    if cfg['tok']:
        headers['x-oss-security-token'] = cfg['tok']
    if content_type:
        headers['content-type'] = content_type
    auth = _authorization(method, _canonical_uri(cfg['bucket'], key),
                          _collect_canon_headers(headers), [], payload_hash,
                          ts, cfg['ak'], cfg['sk'], cfg['region'])
    headers['authorization'] = auth
    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    return _TRANSPORT(req, _OP_TIMEOUT_S)


# ---------------- 读写 ----------------

def _key(sha256, lanes):
    """缓存对象键：泳道开关折进键体——泳道组合不匹配的存档物理上不可命中
    （防毒化，2026-11-07）；旧版无 lanes 前缀条目对新查询自然 miss。"""
    return f'{CACHE_MV}/{lanes}/{sha256}.json'


def lookup(sha256, ocr_dim, vis_dim, lanes):
    """查缓存。命中返回已校验的响应 dict；任何非命中（miss/异常/校验失败/
    泳道组合不匹配）返回 None（记一行日志 + last_error），绝不抛给调用方。
    lanes：请求泳道开关两位，须与 store 同口径（键隔离，见 _key）。

    校验全过才算命中：①md5(body)==ETag（防截断；ETag 缺失=校验失败）
    ②JSON 可解析 ③响应 schema 合法（见 _schema_ok）。
    """
    if not sha256:
        return None
    cfg, reason = _resolve_config()
    if cfg is None:
        _log_disabled_once('disabled: ' + reason)
        return None
    try:
        status, hdrs, body = _oss_request(cfg, 'GET', _key(sha256, lanes),
                                          None, None)
    except Exception as e:  # noqa: BLE001 —— 传输异常一律当 miss
        if getattr(e, 'status', None) == 404:
            return None   # 404 干净 miss（非故障，不设 last_error）
        _set_error(f'GET {type(e).__name__}: {str(e)[:200]}')
        _log(f'{sha256[:12]}: GET {type(e).__name__}: {str(e)[:200]} → miss')
        return None
    if status == 404:
        return None   # 干净 miss（非故障，不设 last_error）
    if status != 200:
        _set_error(f'GET status={status}')
        _log(f'{sha256[:12]}: GET status={status} → miss')
        return None
    try:
        # OSS ETag is uppercase hex → lower() before compare (live A/B found 2026-10-17)
        etag = (hdrs.get('etag') or '').strip('"').lower()
        if not etag:
            _set_error('GET ETag missing')
            _log(f'{sha256[:12]}: ETag missing → miss')
            return None
        if hashlib.md5(body).hexdigest() != etag:
            _set_error('md5/etag mismatch')
            _log(f'{sha256[:12]}: etag/md5 mismatch → miss')
            return None
        data = json.loads(body.decode('utf-8'))
        why = _schema_ok(data, ocr_dim, vis_dim)
        if why:
            _set_error(why)
            _log(f'{sha256[:12]}: {why} → miss')
            return None
        return data
    except Exception as e:  # noqa: BLE001
        _set_error(f'GET parse {type(e).__name__}: {str(e)[:100]}')
        _log(f'{sha256[:12]}: parse {type(e).__name__} → miss')
        return None


def store(sha256, data, partial, lanes):
    """best-effort 写缓存。仅「完整成功」的结果允许入缓存（ok==true 且
    partial 为空）；否则直接拒绝（防毒化），只记日志。任何异常只记日志，
    绝不向上抛。lanes：请求泳道开关两位（与 lookup 同口径，见 _key）。
    PUT 首发 1 次 + 最多 3 次短退避重试；每次尝试重新调 _oss_request 生成
    新时间戳与签名（headers 禁止提到循环外，否则重试必 403）。全部失败
    只打一行汇总日志（总尝试次数+最后 status），返回 status string 供日志。"""
    if not sha256:
        return
    if partial:
        _log(f'{sha256[:12]}: partial={partial} 不入缓存')
        return
    if not isinstance(data, dict) or data.get('ok') is not True:
        _log(f'{sha256[:12]}: ok!=true 不入缓存')
        return
    cfg, reason = _resolve_config()
    if cfg is None:
        _log_disabled_once('disabled: ' + reason)
        return
    try:
        body = json.dumps(data, ensure_ascii=False).encode('utf-8')
        key = _key(sha256, lanes)
        last = 'unknown'
        for attempt in range(4):
            try:
                # 每次尝试都重进 _oss_request：时间戳/签名在循环内生成，
                # 杜绝旧签名跨尝试复用导致的 403。
                status, _hdrs, _rb = _oss_request(cfg, 'PUT', key, body,
                                                  'application/json')
                last = str(status)
            except Exception as e:  # noqa: BLE001 —— 含 HTTP 错误体（status=… body=…）
                last = type(e).__name__
                status = None
            if status == 200:
                _log(f'{sha256[:12]}: stored')
                return 'ok'
            if attempt < 3:
                time.sleep(0.2 * (attempt + 1))
        _set_error(f'PUT failed after 4 attempts: {last}')
        _log(f'{sha256[:12]}: PUT failed after 4 attempts, last={last} (ignored)')
        return last
    except Exception as e:  # noqa: BLE001
        _set_error(f'PUT {type(e).__name__}: {str(e)[:200]}')
        _log(f'{sha256[:12]}: PUT {type(e).__name__}: {str(e)[:200]} (ignored)')
        return type(e).__name__


# ---------------- /cachez 诊断 ----------------

def _probe(cfg):
    """PUT 再 GET 探针对象（每调用覆写同一 key，不累积）。返回
    {'put':{ok,ms,err}, 'get':{ok,ms,err}}；任何异常都落在 err，绝不抛。"""
    key = f'{CACHE_MV}/{_PROBE_KEY}'
    body = json.dumps({'t': int(time.time())}, ensure_ascii=False).encode('utf-8')
    out = {}
    for step, method, payload, ctype in (('put', 'PUT', body, 'application/json'),
                                         ('get', 'GET', None, None)):
        t0 = time.time()
        try:
            status, _h, _b = _oss_request(cfg, method, key, payload, ctype)
            ok = (status == 200)
            err = None if ok else f'status={status}'
        except Exception as e:  # noqa: BLE001 —— 含 HTTP 错误体（status=… body=…）
            ok = False
            err = f'{type(e).__name__}: {str(e)[:200]}'
            _set_error(f'probe {step} {err}')
        out[step] = {'ok': ok, 'ms': int((time.time() - t0) * 1000), 'err': err}
    return out


def diagnose():
    """给 GET /cachez 的诊断 dict（presence-only，绝不回传凭证值）。"""
    cfg, reason = _resolve_config()
    res = {
        'cache': 'enabled' if cfg else 'disabled',
        'reason': reason,
        'bucket': os.environ.get('OSS_BUCKET', ''),
        'endpoint': os.environ.get('OSS_ENDPOINT', ''),
        'region': (cfg['region'] if cfg else None),
        'mv': CACHE_MV,
        'creds': {
            'key_id': bool(os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_ID', '')),
            'secret': bool(os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_SECRET', '')),
            # 两种 token env 名任一存在即 true。
            'security_token': bool(os.environ.get('ALIBABA_CLOUD_ACCESS_KEY_SECURITY_TOKEN', '')
                                   or os.environ.get('ALIBABA_CLOUD_SECURITY_TOKEN', '')),
        },
        'last_error': _last_error,
        'probe': None,
    }
    if cfg is not None:
        res['probe'] = _probe(cfg)
    return res


# ---------------- schema 校验 ----------------

FACE_VEC_DIM = 512

# faces 泳道白名单（MINOR faces-blind-replay，2026-11-07 批修；fix-r1 纠 bbox
# 形状）：face FC 每脸字段固定为纯数据——bbox[4 数值]（face_pipeline.py
# bbox_orig 原样透传，app.py 不转换）+ score + vec(512) + crop (112×112
# JPEG base64 str) + eye_ratio + energy（face_pipeline.py 契约）。
# 无任何请求本地状态（临时路径/内部 id）字段；出现白名单外键或类型越界
# → 整条缓存条目作废（miss → fail-open 重算），毒化/外来条目不得原样回放。
_FACE_KEYS = {'bbox', 'score', 'vec', 'crop', 'eye_ratio', 'energy'}
_CROP_MAX_CHARS = 60 * 1024    # 112×112 q85 JPEG base64 实测 ~8-10KB；上限防异常巨载荷


def _faces_ok(faces):
    """faces 载荷形状门：合法返回 True。每脸 dict 键集 ⊆ 白名单；bbox 必为
    恰含 4 个数值的 list（与 face_pipeline.py bbox_orig 同形；dict 形态属
    误判契约，拒收）；vec 必为 512 数值 list（None 不允许——face FC
    恒回 512 维向量）；crop 必为有界 base64 str；score/eye_ratio/energy 若在
    必为数值。任何越界 → False（调用方整条作废）。"""
    for f in faces:
        if not isinstance(f, dict) or (set(f.keys()) - _FACE_KEYS):
            return False
        bbox = f.get('bbox')
        if not (isinstance(bbox, list) and len(bbox) == 4
                and all(isinstance(v, (int, float))
                        and not isinstance(v, bool) for v in bbox)):
            return False
        v = f.get('vec')
        if not (isinstance(v, list) and len(v) == FACE_VEC_DIM
                and all(isinstance(x, (int, float)) and not isinstance(x, bool)
                        for x in v)):
            return False
        crop = f.get('crop')
        if not (isinstance(crop, str) and 0 < len(crop) <= _CROP_MAX_CHARS):
            return False
        for k in ('score', 'eye_ratio', 'energy'):
            if k in f and (not isinstance(f[k], (int, float))
                           or isinstance(f[k], bool)):
                return False
    return True


def _schema_ok(data, ocr_dim, vis_dim):
    """校验缓存条目是否符合 app.py 响应 schema。合法返回 ''（空串），否则
    返回一句失败原因（供日志）。缓存的都是完整成功条目，故 partial 恒空。"""
    if not isinstance(data, dict):
        return 'cached not a dict'
    if not _REQUIRED.issubset(data.keys()):
        return 'missing fields'
    if data.get('ok') is not True:
        return 'ok != true'
    if not isinstance(data.get('photo_id'), str):
        return 'photo_id not str'
    if not _dim_ok(data.get('ocr_vec'), ocr_dim):
        return f'ocr_vec dim != {ocr_dim} (or not list/None)'
    if not _dim_ok(data.get('visual_vec'), vis_dim):
        return f'visual_vec dim != {vis_dim} (or not list/None)'
    t = data.get('tags')
    if t is not None and not _tags_ok(t):
        return 'tags malformed'
    if data.get('partial') != []:
        return 'partial not empty'
    # faces 校验：纯数据形状门（白名单键集+逐字段类型/维度，见 _faces_ok）——
    # 任何毒化/外来条目（含请求本地状态字段）整条作废，绝不原样回放。
    faces = data.get('faces')
    if faces is not None:
        if not isinstance(faces, list) or not _faces_ok(faces):
            return 'faces malformed'
    return ''


def _dim_ok(v, dim):
    """None 允许（泳道未跑）；否则必须是长度为 dim 的 list。"""
    return v is None or (isinstance(v, list) and len(v) == dim)


def _tags_ok(t):
    """tags 必须是 list，每项 [str, number]，长度 <= 15。"""
    if not isinstance(t, list) or len(t) > _MAX_TAGS:
        return False
    for item in t:
        if (not isinstance(item, list) or len(item) != 2
                or not isinstance(item[0], str)
                or not isinstance(item[1], (int, float))):
            return False
    return True
