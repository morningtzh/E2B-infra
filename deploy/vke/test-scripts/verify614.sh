#!/bin/bash
# 在 6.14 内核上重跑全链路验证。
# 调用方式:所有 HTTP 请求通过 clickhouse-0 里的 wget 发(它自带 GNU wget 1.21.2),
# 避免每次新建 pod 装 apt —— 那个做法已经卡死过两次。
set -u
export KUBECONFIG="$HOME/.secrets/E2B/E2B-Cluster-kube.conf"
export HTTPS_PROXY= HTTP_PROXY=

NS=e2b-experiment
API=http://api.e2b-experiment.svc.cluster.local:3000
TEAM=29e4c6eb-7e6f-48f1-bd2a-d69111f2a974
W=/tmp/v614
mkdir -p "$W"

TOKEN=$(kubectl -n $NS get secret e2b-api-secrets -o jsonpath='{.data.admin-token}' 2>/dev/null | base64 -d)
[ ${#TOKEN} -eq 64 ] || { echo "取 ADMIN_TOKEN 失败"; exit 1; }

# req <method> <path> <body-file-or-empty> → stdout 是响应体
req() {
  local m="$1" p="$2" bf="${3:-}"
  local args=(-q -O - "--header=X-Admin-Token: $TOKEN" "--header=X-Team-ID: $TEAM" --timeout=40)
  if [ -n "$bf" ]; then
    args+=("--method=$m" "--header=Content-Type: application/json" "--body-data=$(cat "$bf")")
  elif [ "$m" != "GET" ]; then
    args+=("--method=$m")
  fi
  kubectl -n $NS exec clickhouse-0 -- wget "${args[@]}" "$API$p" 2>/dev/null
}

jqq() { python3 -c "import sys,json
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
print(d.get('$1','') if isinstance(d,dict) else '')"; }

say() { printf '%s\n' "$*"; }

say "========== 1. 强制重建模板(force=true,绕过 TOS 缓存) =========="
printf '{"name":"smoke-614f","cpuCount":2,"memoryMB":1024}' > "$W/t.json"
req POST /v3/templates "$W/t.json" > "$W/tr.json"
TID=$(jqq templateID < "$W/tr.json")
BID=$(jqq buildID   < "$W/tr.json")
say "  templateID = ${TID:-失败}"
say "  buildID    = ${BID:-失败}"
[ -n "$TID" ] || { say "  建模板失败:"; cat "$W/tr.json"; exit 1; }
echo "$TID" > "$W/tid"; echo "$BID" > "$W/bid"

printf '{"fromImage":"ubuntu:22.04","steps":[],"startCmd":"","readyCmd":"","force":true}' > "$W/b.json"
req POST "/v2/templates/$TID/builds/$BID" "$W/b.json" > "$W/br.json" 2>&1
say "  构建已发起 $(date +%H:%M:%S)  返回体 $(stat -c %s "$W/br.json") 字节"

say ""
say "========== 2. 轮询构建(最多 25 分钟) =========="
LAST=0
for i in $(seq 1 75); do
  req GET "/templates/$TID/builds/$BID/status" > "$W/s.json"
  ST=$(jqq status < "$W/s.json")
  N=$(python3 -c "import sys,json;print(len(json.load(sys.stdin).get('logEntries',[])))" < "$W/s.json" 2>/dev/null || echo 0)
  if [ "${N:-0}" != "$LAST" ]; then
    say "  [$(date +%H:%M:%S)] status=$ST  日志 $LAST→$N"
    python3 -c "
import sys,json
d=json.load(sys.stdin); le=d.get('logEntries',[])
for e in le[$LAST:][-4:]:
    print('      ' + (e.get('step') or '-') + ' | ' + e.get('message','')[:105])
" < "$W/s.json" 2>/dev/null
    LAST=$N
  fi
  case "$ST" in
    ready) say "  → BUILD READY (第 $i 次轮询)"; break;;
    error) say "  → BUILD ERROR"; python3 -c "
import sys,json
for e in json.load(sys.stdin).get('logEntries',[])[-12:]:
    print('      ' + e.get('message','')[:130])
" < "$W/s.json"; exit 1;;
  esac
  sleep 20
done
[ "$ST" = "ready" ] || { say "  超时,最后状态 $ST"; exit 1; }

say ""
say "========== 3. 起沙箱 =========="
printf '{"templateID":"%s","timeout":900}' "$TID" > "$W/sb.json"
req POST /sandboxes "$W/sb.json" > "$W/sbr.json"
SID=$(jqq sandboxID < "$W/sbr.json")
TOK=$(jqq envdAccessToken < "$W/sbr.json")
say "  sandboxID = ${SID:-失败}"
[ -n "$SID" ] || { say "  起沙箱失败:"; cat "$W/sbr.json"; exit 1; }
echo "$SID" > "$W/sid"; echo "$TOK" > "$W/tok"
req GET /sandboxes | python3 -c "
import sys,json
for s in json.load(sys.stdin): print('  ' + s['sandboxID'] + '  state=' + str(s.get('state')))
" 2>/dev/null

say ""
say "========== 4. 在 VM 里执行命令 =========="
CIP=$(kubectl -n $NS get svc client-proxy -o jsonpath='{.spec.clusterIP}')
# Connect streaming envelope: 1 字节 flags(0) + 4 字节大端长度 + JSON
python3 - "$W/env.b64" <<'PYEOF'
import json, struct, base64, sys
cmd = ("uname -r; nproc; free -m | sed -n 2p; "
       ". /etc/os-release && echo $PRETTY_NAME; "
       "stat -c '%A' /sys/fs/cgroup/memory.peak 2>/dev/null || echo no-guest-mempeak")
msg = json.dumps({"process": {"cmd": "/bin/sh", "args": ["-c", cmd]}}).encode()
open(sys.argv[1], "w").write(base64.b64encode(struct.pack('>BI', 0, len(msg)) + msg).decode())
PYEOF
B64=$(cat "$W/env.b64")

cat > "$W/exec.yaml" <<YEOF
apiVersion: v1
kind: Pod
metadata: { name: ex614, namespace: $NS }
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: clickhouse/clickhouse-server:25.8.30.16
      command: ["/bin/bash","-c"]
      args:
        - |
          echo "$B64" | base64 -d > /tmp/body.bin
          wget -q -O - --method=POST \\
            --header="E2b-Sandbox-Id: $SID" \\
            --header="E2b-Sandbox-Port: 49983" \\
            --header="X-Access-Token: $TOK" \\
            --header="Content-Type: application/connect+json" \\
            --header="Connect-Protocol-Version: 1" \\
            --body-file=/tmp/body.bin --timeout=60 \\
            http://$CIP:3002/process.Process/Start 2>&1 | tr -c '[:print:]\\n' '\\n' | grep -v '^\$'
      resources: { requests: { cpu: 50m, memory: 128Mi } }
YEOF
kubectl apply -f "$W/exec.yaml" >/dev/null 2>&1
for i in $(seq 1 24); do
  ph=$(kubectl -n $NS get pod ex614 -o jsonpath='{.status.phase}' 2>/dev/null)
  case "$ph" in Succeeded|Failed) break;; esac
  sleep 5
done
kubectl -n $NS logs ex614 2>&1 > "$W/exec.out"
say "  --- 原始响应 ---"
sed 's/^/    /' "$W/exec.out" | head -12
say "  --- 解码 stdout ---"
python3 - "$W/exec.out" <<'PYEOF'
import re, base64, sys
t = open(sys.argv[1]).read()
outs = re.findall(r'"stdout":"([^"]+)"', t)
for b in outs:
    try: print('    ' + base64.b64decode(b).decode().rstrip())
    except Exception: pass
if not outs: print('    (没有 stdout,见上面原始响应)')
PYEOF
kubectl -n $NS delete pod ex614 --wait=false >/dev/null 2>&1

say ""
say "========== 5. pause / resume =========="
req POST "/sandboxes/$SID/pause" "" > "$W/p.json" 2>&1
say "  pause  返回体 $(stat -c %s "$W/p.json") 字节(空=204)"
sleep 6
printf '{"timeout":600}' > "$W/r.json"
req POST "/sandboxes/$SID/resume" "$W/r.json" > "$W/rr.json" 2>&1
RSID=$(jqq sandboxID < "$W/rr.json")
say "  resume sandboxID = ${RSID:-失败}"
sleep 6
req GET /sandboxes | python3 -c "
import sys,json
l=json.load(sys.stdin)
print('  ' + ('(无)' if not l else l[0]['sandboxID'] + '  state=' + str(l[0].get('state'))))
" 2>/dev/null

say ""
say "========== 6. memory.peak 指标语义(只有 6.14 能验) =========="
say "  6.8 上 memory.peak 只读 → cgroup_memory_peak_bytes 是历史累计峰值"
say "  6.14 可写 → 应该是区间峰值(每次采样后重置)"
kubectl -n $NS exec clickhouse-0 -- clickhouse-client --user clickhouse --password clickhouse \
  --query "SELECT sandbox_id, count() AS samples, min(cgroup_memory_peak_bytes) AS min_peak, max(cgroup_memory_peak_bytes) AS max_peak FROM sandbox_host_stats WHERE sandbox_id = '$SID' GROUP BY sandbox_id FORMAT Vertical" 2>&1 | sed 's/^/    /'

say ""
say "========== 7. 清理 =========="
req DELETE "/sandboxes/$SID" "" >/dev/null 2>&1
sleep 4
req GET /sandboxes | python3 -c "
import sys,json
l=json.load(sys.stdin); print('  剩余沙箱: ' + ('无' if not l else str(len(l))))
" 2>/dev/null
say ""
say "完成 $(date +%H:%M:%S)"
