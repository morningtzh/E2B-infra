#!/usr/bin/env python3
"""沙箱容量压测器。

关键设计:必须区分三类失败,混在一起会把"瞬时限流"当成"容量上限":

  START_GATE     "too many sandboxes starting on this node"
                 → tryAcquireStart 对 create 是非阻塞的,并发高就会撞。
                   这是吞吐限流,不是容量上限,必须重试。
  NODE_CAPACITY  "max number of running sandboxes on node reached (N)"
                 → 真正的容量墙。注意它的文案里【也】带 "please retry",
                   所以不能靠 "please retry" 来分类。
  TIER_QUOTA     HTTP 429 "maximum number of concurrent E2B sandboxes"
                 → 数据库里的 team 配额。

MODE=ramp|cleanup|count
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

API = os.environ.get("E2B_API", "http://api.e2b-experiment.svc.cluster.local:3000")
TEAM = os.environ.get("E2B_TEAM", "29e4c6eb-7e6f-48f1-bd2a-d69111f2a974")
TOKEN = os.environ["E2B_ADMIN_TOKEN"]
TID = os.environ.get("E2B_TEMPLATE_ID", "")
MODE = os.environ.get("MODE", "count")
TARGET = int(os.environ.get("TARGET", "25"))
CONC = int(os.environ.get("CONC", "20"))
MAX_RETRY_START = int(os.environ.get("MAX_RETRY_START", "12"))
MAX_RETRY_CAP = int(os.environ.get("MAX_RETRY_CAP", "2"))
SBX_TIMEOUT = int(os.environ.get("SBX_TIMEOUT", "1800"))


def http(method, path, body=None, timeout=180):
    """返回 (status, body_text)。非 2xx 不抛异常。"""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method)
    req.add_header("X-Admin-Token", TOKEN)
    req.add_header("X-Team-ID", TEAM)
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:                      # 超时/连接错误
        return 0, "%s: %s" % (type(e).__name__, e)


def classify(status, text):
    t = text.lower()
    if status in (200, 201):
        return "OK"
    # 顺序要紧:NODE_CAPACITY 的文案里也有 "please retry"
    if "max number of running sandboxes on node reached" in t:
        return "NODE_CAPACITY"
    if "too many sandboxes starting" in t:
        return "START_GATE"
    if "not enough free hugepages" in t or "cannot allocate" in t:
        return "HUGEPAGE"
    if status == 429:
        return "TIER_QUOTA"
    if "no node" in t or "no capacity" in t or "not available" in t:
        return "NO_NODE"
    if status == 0:
        return "CLIENT_ERR"
    return "HTTP_%d" % status


def create_one(_i):
    body = {"templateID": TID, "timeout": SBX_TIMEOUT}
    start = time.time()
    tries = 0
    gate_hits = 0
    cap_hits = 0
    while True:
        tries += 1
        st, tx = http("POST", "/sandboxes", body)
        kind = classify(st, tx)
        if kind == "OK":
            try:
                sid = json.loads(tx).get("sandboxID", "")
            except Exception:
                sid = ""
            return ("OK", sid, time.time() - start, tries, gate_hits, cap_hits, "")
        if kind == "START_GATE" and gate_hits < MAX_RETRY_START:
            gate_hits += 1
            time.sleep(min(0.25 * gate_hits, 3.0))
            continue
        if kind == "NODE_CAPACITY" and cap_hits < MAX_RETRY_CAP:
            cap_hits += 1
            time.sleep(1.0)
            continue
        return (kind, "", time.time() - start, tries, gate_hits, cap_hits, tx[:200])


def list_ids():
    st, tx = http("GET", "/sandboxes", timeout=300)
    if st not in (200, 201):
        print("  list failed HTTP %d %s" % (st, tx[:160]))
        return []
    try:
        return [s["sandboxID"] for s in json.loads(tx)]
    except Exception as e:
        print("  list parse failed: %s" % e)
        return []


def do_ramp():
    print("=== ramp TARGET=%d CONC=%d ===" % (TARGET, CONC))
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=CONC) as ex:
        res = list(ex.map(create_one, range(TARGET)))
    el = time.time() - t0

    kinds = Counter(r[0] for r in res)
    ok = [r for r in res if r[0] == "OK"]
    lat = sorted(r[2] for r in ok)
    gate_total = sum(r[4] for r in res)
    cap_total = sum(r[5] for r in res)

    print("  elapsed        %.1fs" % el)
    print("  OK             %d / %d" % (len(ok), TARGET))
    if el > 0:
        print("  throughput     %.1f creates/s" % (len(ok) / el))
    print("  retry hits     START_GATE=%d NODE_CAPACITY=%d" % (gate_total, cap_total))
    print("  outcomes       %s" % dict(kinds))
    if lat:
        def p(q):
            return lat[min(int(len(lat) * q), len(lat) - 1)]
        print("  create latency p50=%.2fs p90=%.2fs p99=%.2fs max=%.2fs"
              % (p(0.5), p(0.9), p(0.99), lat[-1]))
    msgs = Counter(r[6] for r in res if r[0] != "OK" and r[6])
    if msgs:
        print("  --- failure messages ---")
        for m, c in msgs.most_common(5):
            print("    %dx %s" % (c, m.replace("\n", " ")[:170]))
    print("  LIVE_NOW       %d" % len(list_ids()))


def do_cleanup():
    t0 = time.time()
    total = 0
    for rnd in range(1, 8):
        ids = list_ids()
        if not ids:
            print("  round %d: empty" % rnd)
            break
        print("  round %d: deleting %d" % (rnd, len(ids)))
        with ThreadPoolExecutor(max_workers=min(CONC, 60)) as ex:
            list(ex.map(lambda s: http("DELETE", "/sandboxes/" + s, timeout=180), ids))
        total += len(ids)
        time.sleep(4)
    print("  DELETED=%d elapsed=%.1fs REMAINING=%d" % (total, time.time() - t0, len(list_ids())))


def do_count():
    ids = list_ids()
    print("  LIVE=%d" % len(ids))
    st, tx = http("GET", "/nodes")
    if st == 200:
        try:
            for n in json.loads(tx):
                print("    node=%-16s status=%-7s sandboxes=%-5s max=%-5s starting=%s okc=%s failc=%s"
                      % (n.get("id"), n.get("status"), n.get("sandboxCount"),
                         n.get("maxSandboxes"), n.get("sandboxStartingCount"),
                         n.get("createSuccesses"), n.get("createFails")))
        except Exception as e:
            print("    nodes parse failed: %s" % e)


if MODE == "ramp":
    do_ramp()
elif MODE == "cleanup":
    do_cleanup()
else:
    do_count()
