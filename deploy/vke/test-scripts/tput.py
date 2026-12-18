#!/usr/bin/env python3
"""创建吞吐曲线 + 瓶颈定位。

做法:逐级抬并发,每级测实际吞吐,同时用独立线程高频采样 /nodes 的
sandboxStartingCount。如果吞吐不随并发上升、而 starting 顶在某个整数不动,
那个整数就是瓶颈(max-starting-instances-per-node)。

MODE=curve  跑吞吐曲线
MODE=probe  单个创建的分段耗时
"""
import json
import os
import statistics
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

API = "http://api.e2b-experiment.svc.cluster.local:3000"
TEAM = "29e4c6eb-7e6f-48f1-bd2a-d69111f2a974"
TOKEN = os.environ["E2B_ADMIN_TOKEN"]
TID = os.environ["E2B_TEMPLATE_ID"]
AUTH = {"X-Admin-Token": TOKEN, "X-Team-ID": TEAM}
MODE = os.environ.get("MODE", "curve")


def http(method, path, body=None, timeout=240):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method)
    for k, v in AUTH.items():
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


def nodes():
    st, tx, _ = http("GET", "/nodes", timeout=30)
    if st != 200:
        return []
    try:
        return json.loads(tx)
    except Exception:
        return []


def live_count():
    st, tx, _ = http("GET", "/sandboxes", timeout=300)
    if st != 200:
        return -1
    try:
        return len(json.loads(tx))
    except Exception:
        return -1


def cleanup(conc=60):
    for _ in range(8):
        st, tx, _ = http("GET", "/sandboxes", timeout=300)
        if st != 200:
            break
        try:
            ids = [s["sandboxID"] for s in json.loads(tx)]
        except Exception:
            break
        if not ids:
            break
        with ThreadPoolExecutor(max_workers=conc) as ex:
            list(ex.map(lambda s: http("DELETE", "/sandboxes/" + s, timeout=180), ids))
        time.sleep(3)


class Sampler(threading.Thread):
    """高频采样 sandboxStartingCount —— 瓶颈的直接证据。"""

    def __init__(self):
        super().__init__(daemon=True)
        self.stop = threading.Event()
        self.samples = []      # [(t, [per-node starting], [per-node sbx])]

    def run(self):
        while not self.stop.is_set():
            ns = nodes()
            if ns:
                self.samples.append((
                    time.time(),
                    [n.get("sandboxStartingCount") or 0 for n in ns],
                    [n.get("sandboxCount") or 0 for n in ns],
                ))
            time.sleep(0.15)

    def report(self):
        if not self.samples:
            return "  (无采样)"
        per_node_peak = []
        nnodes = len(self.samples[0][1])
        for i in range(nnodes):
            vals = [s[1][i] for s in self.samples]
            per_node_peak.append(max(vals))
        allv = [v for s in self.samples for v in s[1]]
        nz = [v for v in allv if v > 0]
        return ("  starting 采样 %d 次  每节点峰值=%s  非零样本 %d 个  "
                "非零均值=%.1f  全局最大=%d" % (
                    len(self.samples), per_node_peak, len(nz),
                    (statistics.mean(nz) if nz else 0), (max(allv) if allv else 0)))


def create_one(_i):
    t0 = time.time()
    st, tx, el = http("POST", "/sandboxes", {"templateID": TID, "timeout": 900})
    if st in (200, 201):
        return ("OK", el)
    low = tx.lower()
    if "too many sandboxes starting" in low:
        return ("START_GATE", el)
    if "max number of running sandboxes" in low:
        return ("NODE_CAP", el)
    if st == 429:
        return ("TIER", el)
    if st == 503:
        return ("503_PLACEMENT", el)
    return ("HTTP_%d" % st, el)


def run_level(target, conc):
    sampler = Sampler()
    sampler.start()
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=conc) as ex:
        res = list(ex.map(create_one, range(target)))
    el = time.time() - t0
    sampler.stop.set()
    sampler.join(timeout=3)

    kinds = Counter(r[0] for r in res)
    ok = [r[1] for r in res if r[0] == "OK"]
    ok.sort()

    def p(q):
        return ok[min(int(len(ok) * q), len(ok) - 1)] if ok else 0

    print("  并发 %-4d 请求 %-4d → OK %-4d  耗时 %6.1fs  吞吐 %6.1f/s  (每节点 %5.1f/s)"
          % (conc, target, len(ok), el, len(ok) / el if el else 0,
             len(ok) / el / 2 if el else 0))
    print("    延迟 p50=%.2fs p90=%.2fs p99=%.2fs max=%.2fs" % (p(0.5), p(0.9), p(0.99), ok[-1] if ok else 0))
    if len(kinds) > 1 or "OK" not in kinds:
        print("    结果分布 %s" % dict(kinds))
    print(sampler.report())
    return len(ok) / el if el else 0


if MODE == "curve":
    print("=== 创建吞吐曲线(每级跑完清空)===")
    print()
    levels = [(60, 10), (120, 20), (160, 40), (240, 80), (320, 160), (400, 300)]
    best = 0.0
    for target, conc in levels:
        cleanup()
        time.sleep(2)
        n = live_count()
        if n != 0:
            print("  (清理后仍有 %d 个,跳过本级)" % n)
            continue
        t = run_level(target, conc)
        best = max(best, t)
        print()
    cleanup()
    print("=== 峰值吞吐 %.1f creates/s 合计,%.1f/s 每节点 ===" % (best, best / 2))
    print("    目标 100/s/台 = 200/s 合计 → %s" % ("达到" if best >= 200 else "未达到,差 %.1fx" % (200 / best if best else 0)))

elif MODE == "probe":
    print("=== 单个创建的耗时(串行 12 次,看稳定值)===")
    cleanup()
    lat = []
    for i in range(12):
        st, tx, el = http("POST", "/sandboxes", {"templateID": TID, "timeout": 300})
        lat.append(el)
        print("  #%-2d HTTP %d  %.3fs" % (i + 1, st, el))
    print("  串行 p50=%.3fs  → 理论单流吞吐 %.1f/s" % (
        sorted(lat)[len(lat) // 2], 1 / (sorted(lat)[len(lat) // 2])))
    cleanup()
