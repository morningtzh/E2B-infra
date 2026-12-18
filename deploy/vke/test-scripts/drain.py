#!/usr/bin/env python3
"""缩容流程测试:设不可用 → 验证不再接新 → 等排空。

PHASE=drain   设 draining 并验证隔离效果
PHASE=watch   轮询等排空
PHASE=status  只看状态
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

API = "http://api.e2b-experiment.svc.cluster.local:3000"
TEAM = "29e4c6eb-7e6f-48f1-bd2a-d69111f2a974"
TOKEN = os.environ["E2B_ADMIN_TOKEN"]
TID = os.environ.get("E2B_TEMPLATE_ID", "")
TARGET_NODE = os.environ.get("TARGET_NODE", "192.168.129.119")
KEEP_NODE = os.environ.get("KEEP_NODE", "192.168.129.159")
PHASE = os.environ.get("PHASE", "status")
AUTH = {"X-Admin-Token": TOKEN, "X-Team-ID": TEAM}


def http(m, p, b=None, t=180, auth=None):
    d = json.dumps(b).encode() if b is not None else None
    r = urllib.request.Request(API + p, data=d, method=m)
    for k, v in (auth or AUTH).items():
        r.add_header(k, v)
    if d:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=t) as x:
            return x.status, x.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:
        return 0, "%s: %s" % (type(e).__name__, e)


def nodes():
    st, tx = http("GET", "/nodes", t=60)
    if st != 200:
        print("  /nodes -> HTTP %d %s" % (st, tx[:120]))
        return []
    return json.loads(tx)


def show_nodes(label):
    print("  %s" % label)
    for n in nodes():
        mark = "  <<< 待删" if n.get("id") == TARGET_NODE else ""
        print("    %-16s status=%-9s sandboxes=%-4s starting=%-3s%s" % (
            n.get("id"), n.get("status"), n.get("sandboxCount"),
            n.get("sandboxStartingCount"), mark))


def node_sandboxes(node_id):
    """逐节点的沙箱列表 —— 验证隔离效果的直接证据。"""
    st, tx = http("GET", "/nodes/%s/sandboxes" % node_id, t=120)
    if st != 200:
        return None, "HTTP %d %s" % (st, tx[:100])
    try:
        d = json.loads(tx)
        lst = d if isinstance(d, list) else d.get("sandboxes", [])
        return lst, None
    except Exception as e:
        return None, str(e)


if PHASE == "status":
    show_nodes("当前:")
    for nid in (TARGET_NODE, KEEP_NODE):
        lst, err = node_sandboxes(nid)
        print("  %s 的沙箱: %s" % (nid, len(lst) if lst is not None else ("取不到 " + err)))

elif PHASE == "drain":
    show_nodes("=== 1. 设置前 ===")

    print()
    print("=== 2. 把 %s 设为 draining ===" % TARGET_NODE)
    st, tx = http("POST", "/nodes/%s" % TARGET_NODE,
                  {"status": "draining", "owner": "scale-down-test"}, t=120)
    print("  POST /nodes/%s -> HTTP %d  %s" % (TARGET_NODE, st, tx[:120]))
    if st not in (200, 204):
        sys.exit("  设置失败,中止")

    time.sleep(6)
    show_nodes("=== 3. 设置后的状态 ===")

    print()
    print("=== 4. 已有沙箱是否还在(排空的关键:不能立刻被杀)===")
    for nid in (TARGET_NODE, KEEP_NODE):
        lst, err = node_sandboxes(nid)
        print("  %-16s %s 个" % (nid, len(lst) if lst is not None else ("取不到: " + err)))

    print()
    print("=== 5. 新建 20 个,验证是否全部落到 %s ===" % KEEP_NODE)
    before = {n["id"]: n.get("sandboxCount") or 0 for n in nodes()}
    with ThreadPoolExecutor(max_workers=10) as ex:
        res = list(ex.map(
            lambda _: http("POST", "/sandboxes", {"templateID": TID, "timeout": 600}),
            range(20)))
    ok = sum(1 for s, _ in res if s in (200, 201))
    print("  创建 %d/20 成功" % ok)
    fails = {}
    for s, t in res:
        if s not in (200, 201):
            fails[s] = fails.get(s, 0) + 1
    if fails:
        print("  失败: %s" % fails)
        for s, t in res:
            if s not in (200, 201):
                print("    样本 HTTP %d: %s" % (s, t[:160]))
                break

    time.sleep(5)
    after = {n["id"]: n.get("sandboxCount") or 0 for n in nodes()}
    print()
    print("  节点沙箱数变化:")
    for nid in sorted(set(before) | set(after)):
        delta = after.get(nid, 0) - before.get(nid, 0)
        verdict = ""
        if nid == TARGET_NODE:
            verdict = "  ← 应为 0(已 draining)" if delta == 0 else "  ← ⚠️ 仍在接新沙箱!"
        print("    %-16s %3d → %3d  (%+d)%s" % (nid, before.get(nid, 0), after.get(nid, 0), delta, verdict))

elif PHASE == "watch":
    print("=== 轮询等 %s 排空 ===" % TARGET_NODE)
    t0 = time.time()
    last = None
    for i in range(240):          # 240 * 15s = 60 分钟上限
        ns = nodes()
        tgt = next((n for n in ns if n.get("id") == TARGET_NODE), None)
        if tgt is None:
            print("  [%5.0fs] 节点已不在 /nodes 列表里" % (time.time() - t0))
            break
        cnt = tgt.get("sandboxCount") or 0
        if cnt != last:
            others = ", ".join("%s=%s" % (n["id"][-3:], n.get("sandboxCount")) for n in ns if n.get("id") != TARGET_NODE)
            print("  [%5.0fs] %s: %-4d 个  status=%-9s  其他节点 %s" % (
                time.time() - t0, TARGET_NODE, cnt, tgt.get("status"), others))
            last = cnt
        if cnt == 0:
            print("  → 已排空,耗时 %.0f 秒" % (time.time() - t0))
            break
        time.sleep(15)
    else:
        print("  → 60 分钟未排空,放弃等待")
    show_nodes("最终:")
