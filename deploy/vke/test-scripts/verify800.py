#!/usr/bin/env python3
"""满载 800 时的功能验证 + 拒绝延迟测量。

"能创建 800 个" != "800 个都能用"。这里抽样打 envd 的 /health,
走 client-proxy 的头路由(Host 是 ClusterIP 时才会读路由头)。
"""
import json
import os
import random
import time
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

API = "http://api.e2b-experiment.svc.cluster.local:3000"
TEAM = "29e4c6eb-7e6f-48f1-bd2a-d69111f2a974"
TOKEN = os.environ["E2B_ADMIN_TOKEN"]
TID = os.environ.get("E2B_TEMPLATE_ID", "")
CIP = os.environ["CLIENT_PROXY_IP"]
SAMPLE = int(os.environ.get("SAMPLE", "40"))


def http(method, url, body=None, headers=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if data:
        req.add_header("Content-Type", "application/json")
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8", "replace"), time.time() - t0
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), time.time() - t0
    except Exception as e:
        return 0, "%s: %s" % (type(e).__name__, e), time.time() - t0


AUTH = {"X-Admin-Token": TOKEN, "X-Team-ID": TEAM}

print("=== 1. 取全量列表(满载时 list 本身要多久)===")
st, tx, el = http("GET", API + "/sandboxes", headers=AUTH, timeout=300)
ids = []
if st == 200:
    ids = [s["sandboxID"] for s in json.loads(tx)]
print("  HTTP %d  %d 个  耗时 %.2fs  响应体 %d 字节" % (st, len(ids), el, len(tx)))

if not ids:
    raise SystemExit("  列表为空,后面不用测了")

print()
print("=== 2. 抽样 %d 个打 envd /health(经 client-proxy 头路由)===" % SAMPLE)
sample = random.sample(ids, min(SAMPLE, len(ids)))


def health(sid):
    return http(
        "GET", "http://%s:3002/health" % CIP,
        headers={"E2b-Sandbox-Id": sid, "E2b-Sandbox-Port": "49983"},
        timeout=60,
    )


t0 = time.time()
with ThreadPoolExecutor(max_workers=20) as ex:
    res = list(ex.map(health, sample))
el = time.time() - t0
codes = Counter(r[0] for r in res)
lat = sorted(r[2] for r in res)
print("  状态码分布 %s" % dict(codes))
print("  耗时 %.2fs  延迟 p50=%.3fs p90=%.3fs max=%.3fs" % (
    el, lat[len(lat) // 2], lat[int(len(lat) * 0.9)], lat[-1]))
bad = [(r[0], r[1][:100]) for r in res if r[0] not in (200, 204)]
if bad:
    print("  --- 非 2xx 样本 ---")
    for c, m in bad[:5]:
        print("    %s %s" % (c, m.replace("\n", " ")))

print()
print("=== 3. 满载时被拒的延迟(客户端实际要等多久)===")
for i in range(3):
    st, tx, el = http("POST", API + "/sandboxes",
                      body={"templateID": TID, "timeout": 300},
                      headers=AUTH, timeout=300)
    try:
        msg = json.loads(tx).get("error_code") or json.loads(tx).get("message", "")[:60]
    except Exception:
        msg = tx[:60]
    print("  第 %d 次: HTTP %d  等了 %.1fs  %s" % (i + 1, st, el, msg))

print()
print("=== 4. 满载时 GET 单个沙箱 ===")
st, tx, el = http("GET", API + "/sandboxes/" + sample[0], headers=AUTH, timeout=120)
print("  HTTP %d  %.2fs" % (st, el))
if st == 200:
    d = json.loads(tx)
    print("  字段: %s" % sorted(d.keys()))
    print("  state=%s  有 envdAccessToken=%s" % (d.get("state"), "envdAccessToken" in d))
