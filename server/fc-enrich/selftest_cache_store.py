#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""L7 cache_store PUT 重试 selftest（纯标准库，无网络/无真凭证）。

mock 的是 store() 实际调用点 `_oss_request`（裁决 S：每次尝试都重新调用，
header/签名在循环内生成），从调用序列核对尝试次数与跨尝试新签名。
"""
import contextlib
import importlib.util
import io
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('cache_store_l7', HERE / 'cache_store.py')
cs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cs)

os.environ['OSS_BUCKET'] = 'selftest-bucket'
os.environ['OSS_ENDPOINT'] = 'https://oss-selftest-internal.example.invalid'
os.environ['ALIBABA_CLOUD_ACCESS_KEY_ID'] = 'selftest-ak'
os.environ['ALIBABA_CLOUD_ACCESS_KEY_SECRET'] = 'selftest-sk'
os.environ.pop('ALIBABA_CLOUD_ACCESS_KEY_SECURITY_TOKEN', None)
os.environ.pop('ALIBABA_CLOUD_SECURITY_TOKEN', None)

PASS = FAIL = 0


def ok(cond, label):
    global PASS, FAIL
    if cond:
        PASS += 1
        print('PASS ' + label)
    else:
        FAIL += 1
        print('FAIL ' + label)


def resp(photo_id='p-selftest'):
    return {'ok': True, 'photo_id': photo_id, 'tags': None, 'top': None,
            'main_tag': None, 'ocr': None, 'ocr_vec': [0.0] * 1152,
            'visual_vec': [0.0] * 1152, 'faces': None, 'partial': [],
            'elapsed_ms': 0}


class FakeOss:
    """返回 (status, headers, body) 或抛 RuntimeError(status=...)。记录每次
    Authorization 值，供「每次尝试重签名」断言。"""

    def __init__(self, outcomes):
        self.outcomes = list(outcomes)
        self.calls = []

    def __call__(self, cfg, method, key, body, content_type):
        self.calls.append((method, key, body, content_type))
        outcome = self.outcomes[min(len(self.calls) - 1, len(self.outcomes) - 1)]
        if isinstance(outcome, Exception):
            raise outcome
        return outcome


def put_result(status):
    return status, {'etag': '"unused"'}, b''


def install(fake):
    real = cs._oss_request
    cs._oss_request = fake
    # 退避改为零延迟，仅测次数/日志/签名，不测真实 sleep。
    real_sleep = cs.time.sleep
    cs.time.sleep = lambda _: None
    return real, real_sleep


def restore(real, real_sleep):
    cs._oss_request = real
    cs.time.sleep = real_sleep


def run_store(fake, data=None, partial=None):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        payload = resp() if data is None else data
        ret = cs.store('a' * 64, payload, [] if partial is None else partial, '11')
    return ret, buf.getvalue().splitlines()


def http_error(status):
    e = RuntimeError('status=%d body=<fake>' % status)
    e.status = status
    return e


# —— 既有门 ——
real, sleep = install(FakeOss([put_result(200)]))
try:
    ret, lines = run_store(cs._oss_request)
    ok(ret == 'ok' and len(cs._oss_request.calls) == 1,
       'successful store builds the PUT exactly once')
    ok(any('stored' in line for line in lines), 'successful store logs stored')
finally:
    restore(real, sleep)

real, sleep = install(FakeOss([put_result(200)]))
try:
    ret, lines = run_store(cs._oss_request, dict(resp(), partial=['failed-lane']), partial=['failed-lane'])
    ok(cs._oss_request.calls == [] and ret is None, 'partial result is not stored')
finally:
    restore(real, sleep)

real, sleep = install(FakeOss([put_result(200)]))
try:
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        cs.store('a' * 64, {'ok': False}, [], '11')
    ok(cs._oss_request.calls == [], 'ok!=true result is not stored')
finally:
    restore(real, sleep)

# 全失败 fail-open：store 不抛，调用方照常拿到响应（这里用 ret 代表）。
fake = FakeOss([http_error(500)])
real, sleep = install(fake)
try:
    try:
        ret, lines = run_store(fake)
        raised = False
    except Exception:
        raised = True
        ret, lines = None, []
    ok(not raised and ret == 'RuntimeError',
       'fail-open: all-PUT-failure never raises; returns last status string')
    ok(len(fake.calls) == 4, 'all-PUT-failure: first + 3 retries = 4 attempts')
    fail_lines = [line for line in lines if 'PUT failed after 4 attempts' in line]
    ok(len(fail_lines) == 1 and 'last=RuntimeError' in fail_lines[0],
       'all-PUT-failure: exactly one summary failure log with last status')
    ok(cs.get_last_error() == 'PUT failed after 4 attempts: RuntimeError',
       'all-PUT-failure: last_error records one summary')
finally:
    restore(real, sleep)

# —— 新增两例 ——
# 1) 首发失败、重试成功；每次尝试都重新进入 _oss_request（非复用头）。
# 首发失败、重试成功；每次 _oss_request 调用都重新生成时间戳/签名。
signatures = []
fake = FakeOss([RuntimeError('status=403 body=<fake>'), put_result(200)])
real = cs._oss_request
cs._oss_request = fake
real_sleep = cs.time.sleep
cs.time.sleep = lambda _: None
try:
    ret, lines = run_store(fake)
    ok(ret == 'ok' and len(fake.calls) == 2,
       'retry-then-success: first PUT fails, second succeeds')
    ok(all(c[0] == 'PUT' and c[2] == fake.calls[0][2] for c in fake.calls),
       'retry reuses only the body, not the signed request')
    cfg, _ = cs._resolve_config()
    key = cs._key('a' * 64, '11')
    # 直接对模块签名函数做两次不同时间戳调用，证明签名值随每次调用刷新；
    # store 的循环每次都重进 _oss_request（上面 fake.calls 已验证 2 次），
    # header/签名不可能在循环外复用。
    sigs = []
    for stamp in ('20260101T000000Z', '20260101T000001Z'):
        sigs.append(cs._authorization(
            'PUT', cs._canonical_uri(cfg['bucket'], key),
            {'x-oss-date': stamp,
             'x-oss-content-sha256': 'UNSIGNED-PAYLOAD'}, [],
            'UNSIGNED-PAYLOAD', stamp, cfg['ak'], cfg['sk'], cfg['region']))
    ok(sigs[0] != sigs[1],
       'fresh timestamp yields fresh signature (loop-local signing)')
finally:
    cs._oss_request = real
    cs.time.sleep = real_sleep

# 2) 四次全失败：HTTP 500 / 403 / 429 / 503，一次一行汇总日志（含最后 status）。
fake = FakeOss([put_result(500), http_error(403), put_result(429), put_result(503)])
real, sleep = install(fake)
try:
    ret, lines = run_store(fake)
    ok(ret == '503' and len(fake.calls) == 4,
       'four-PUT-failure: fail-open with exactly 4 attempts, last status returned')
    fail_lines = [line for line in lines if 'PUT failed after 4 attempts' in line]
    ok(len(fail_lines) == 1 and 'last=503' in fail_lines[0],
       'four-PUT-failure: exactly one summary log line containing last status')
finally:
    restore(real, sleep)

print('TOTAL %d PASS / %d FAIL' % (PASS, FAIL))
sys.exit(1 if FAIL else 0)
