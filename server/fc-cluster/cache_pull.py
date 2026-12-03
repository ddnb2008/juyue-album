#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cluster server-pull：从 enrich 缓存按 sha 读取视觉/文本向量（只读）。

现役 fc_enrich/cache_store.py 的 V4 签名 + md5/ETag + schema 门最小副本，
env 与现役服务同 bucket/region/凭证；本模块只读，不写缓存。
键格式 {CACHE_MV}/{lanes}/{sha}.json；生产 lanes=11（emb_ocr+emb_vis 全开）。
silent miss 一律返回 None，由调用方决定 inline 补向量或 400。
"""
import hashlib
import hmac
import http.client
import json
import os
import socket
import threading
import urllib.error
import urllib.request
from datetime import datetime, timezone

from cluster_core import _check_deadline

CACHE_MV = 'v3'
_BODY_LIMIT = 16 * 1024 * 1024
_OP_TIMEOUT_S = 3
_PROBE_KEY = '__cachez__.json'
_MAX_TAGS = int(os.environ.get('TAG_TOPK', '15'))
_disabled_logged = False
_last_error = None
# 连接复用必须在模块级：函数体内新建 threading.local() 每次调用都是空对象，
# TCP 保活完全失效（review-L2 B1）。每个线程各自持有一份 (host,port)→conn。
_conn_local = threading.local()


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


def _urllib_transport(request, timeout):
    """默认传输：线程局部 HTTPSConnection 只复用 TCP，不缓存任何凭证/签名。

    - 每次 _oss_request 都重新 _resolve_config()、生成新时间戳与新签名；
      连接复用仅省 TLS 握手（串行实测 ≈32ms/GET）。
    - key=(host,port)，按线程局部存放；RemoteDisconnected/BadStatusLine
      重建一次并重试（幂等 GET）。
    - HTTPError（4xx/5xx）→ RuntimeError + status 属性（404=干净 miss）；
      URLError/socket.timeout/OSError → (0,{},text) 传输失败哨兵。
    测试仍可通过 _set_transport 注入（fn 签名不变）。
    """
    url = request.full_url
    if not url.startswith('https://'):
        # 非 HTTPS 或注入的奇怪 URL：退回原 urllib 语义（不建 keep-alive）。
        try:
            with urllib.request.urlopen(request, timeout=timeout) as r:
                return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read()
        except urllib.error.HTTPError as e:
            snippet = e.read().decode('utf-8', errors='replace').strip()[:400]
            err = RuntimeError(f'status={e.code} body={snippet}')
            err.status = e.code
            raise err
        except (urllib.error.URLError, socket.timeout, TimeoutError, OSError) as e:
            return 0, {}, str(e).encode('utf-8', 'replace')

    rest = url[len('https://'):]
    authority, _, path = rest.partition('/')
    host, sep, port_s = authority.partition(':')
    port = int(port_s) if sep else 443
    path = '/' + path
    method = request.get_method()
    body = request.data
    headers = {k.lower(): v for k, v in request.header_items()}

    local = _conn_local
    key = (host, port)

    def send_once():
        conn = getattr(local, 'conn', None)
        if conn is None or getattr(local, 'conn_key', None) != key:
            conn = http.client.HTTPSConnection(host, port, timeout=timeout)
            local.conn, local.conn_key = conn, key
        try:
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()
            return resp.status, {k.lower(): v for k, v in resp.getheaders()}, resp.read()
        except (http.client.RemoteDisconnected, http.client.BadStatusLine):
            # 对端关闭了保活连接：重建一次重试，幂等 GET 语义不变。
            try:
                conn.close()
            except Exception:
                pass
            local.conn = None
            conn = http.client.HTTPSConnection(host, port, timeout=timeout)
            local.conn, local.conn_key = conn, key
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()
            return resp.status, {k.lower(): v for k, v in resp.getheaders()}, resp.read()

    try:
        return send_once()
    except urllib.error.HTTPError as e:
        snippet = e.read().decode('utf-8', errors='replace').strip()[:400]
        err = RuntimeError(f'status={e.code} body={snippet}')
        err.status = e.code
        raise err
    except (urllib.error.URLError, socket.timeout, TimeoutError, OSError,
            http.client.HTTPException) as e:
        return 0, {}, str(e).encode('utf-8', 'replace')


_TRANSPORT = _urllib_transport   # 模块级；selftest 用 _set_transport 替换


def _set_transport(fn):
    """测试注入传输（fn=None 复位），与现役 cache_store 同款。"""
    global _TRANSPORT
    _TRANSPORT = fn or _urllib_transport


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


def lookup(sha256, ocr_dim, vis_dim, lanes, deadline=None):
    """只读缓存查询：md5(ETag)+schema 全过才算命中，任何异常一律 miss。

    deadline 非 None 时每次 OSS GET 前查死线；越线抛 BudgetExceeded（由
    /cluster 映射为既有 503 语义），绝不落半个缓存命中结果。
    """
    if not sha256:
        return None
    _check_deadline(deadline)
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


# 向量维度（与现役 fc_enrich 一致）
OCR_VEC_DIM = 1024
VIS_VEC_DIM = 1152
PULL_LANES = "11"  # 全泳道存档才能同时重建 d/s/c 三域



# ---- schema gates (minimal copy of live fc_enrich/cache_store.py) ----------

def _dim_ok(v, dim):
    return v is None or (isinstance(v, list) and len(v) == dim)


def _tags_ok(t):
    if not isinstance(t, list) or len(t) > _MAX_TAGS:
        return False
    for item in t:
        if (not isinstance(item, list) or len(item) != 2
                or not isinstance(item[0], str)
                or not isinstance(item[1], (int, float))):
            return False
    return True


def _schema_ok(data, ocr_dim, vis_dim):
    if not isinstance(data, dict):
        return 'cached not a dict'
    if not {'ok', 'photo_id', 'ocr_vec', 'visual_vec', 'partial'}.issubset(data.keys()):
        return 'missing fields'
    if data.get('ok') is not True:
        return 'ok != true'
    if not isinstance(data.get('photo_id'), str):
        return 'photo_id not str'
    if not _dim_ok(data.get('ocr_vec'), ocr_dim):
        return 'ocr_vec dim mismatch'
    if not _dim_ok(data.get('visual_vec'), vis_dim):
        return 'visual_vec dim mismatch'
    t = data.get('tags')
    if t is not None and not _tags_ok(t):
        return 'tags malformed'
    if data.get('partial') != []:
        return 'partial not empty'
    return ''


def vectors_for_sha(sha256, deadline=None):
    """返回 (ocr_vec|None, visual_vec|None)；缓存条目无效/缺席时双 None。"""
    data = lookup(sha256, OCR_VEC_DIM, VIS_VEC_DIM, PULL_LANES, deadline=deadline)
    if data is None:
        return None, None
    return data.get("ocr_vec"), data.get("visual_vec")


def fingerprint():
    """GET /healthz 指纹：mv/lanes/启用态，绝不返回凭证值。"""
    cfg, reason = _resolve_config()
    return {"cache": "enabled" if cfg else "disabled", "reason": reason,
            "mv": CACHE_MV, "lanes": PULL_LANES,
            "ocr_dim": OCR_VEC_DIM, "vis_dim": VIS_VEC_DIM}
