#!/bin/bash
# 跑多个 E2E 测试包并汇总。复用 e2e-run.sh 的连通方式,但:
#   1. 端口转发只建一次,供所有包复用
#   2. 过滤掉 "Command [bash] output" 这类逐字节噪音
#      (Makefile 写死 --format standard-verbose,envd 的流式返回会被打成每字节一行)
set -u
R=/home/user/.paseo/worktrees/01urdc6s/wasteful-termite
NS=e2b-experiment
export KUBECONFIG="$HOME/.secrets/E2B/E2B-Cluster-kube.conf"
K=$(command -v kubectl || echo /usr/bin/kubectl)

cleanup_pf() {
  for p in ${PF1:-} ${PF2:-} ${PF3:-} ${PF4:-}; do kill "$p" 2>/dev/null; done
  wait 2>/dev/null
}
trap cleanup_pf EXIT

HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS port-forward svc/api 13000:3000 >/tmp/pf1.log 2>&1 & PF1=$!
HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS port-forward svc/client-proxy 13002:3002 >/tmp/pf2.log 2>&1 & PF2=$!
OPOD=$(HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS get pods -l app.kubernetes.io/name=orchestrator \
       -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS port-forward "pod/$OPOD" 19090:9090 >/tmp/pf3.log 2>&1 & PF3=$!
HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS port-forward pod/pgrelay 15432:5432 >/tmp/pf4.log 2>&1 & PF4=$!
sleep 8

PGRAW=$(HTTPS_PROXY= HTTP_PROXY= "$K" -n $NS get secret e2b-deps \
        -o jsonpath='{.data.postgres-connection-string}' 2>/dev/null | base64 -d)
export POSTGRES_CONNECTION_STRING=$(printf '%s' "$PGRAW" | sed -E 's|@[^:/]+|@127.0.0.1|; s|:5432|:15432|')
export TESTS_API_SERVER_URL="http://127.0.0.1:13000"
export TESTS_ENVD_PROXY="http://127.0.0.1:13002"
export TESTS_ORCHESTRATOR_HOST="127.0.0.1:19090"
export TESTS_SANDBOX_TEMPLATE_ID="${E2B_TEMPLATE_ID:?先 source env.sh 或手动设}"
export TESTS_E2B_API_KEY="${E2B_API_KEY:?team api-key 取不回来,要新建一个;见 env.sh 顶部注释}"
export TESTS_SANDBOX_TEAM_ID="29e4c6eb-7e6f-48f1-bd2a-d69111f2a974"

cd "$R/tests/integration" || exit 1
export PATH=/home/user/.local/share/mise/installs/go/1.26.5/bin:/usr/bin:/bin:/usr/local/bin
export GOTOOLCHAIN=auto
export GOPROXY=https://goproxy.cn,direct
export NO_PROXY='127.0.0.1,localhost'
export no_proxy='127.0.0.1,localhost'

SUMMARY=/tmp/e2e-summary.txt
: > "$SUMMARY"

for TARGET in "$@"; do
  echo "################ $TARGET ################"
  LOG="/tmp/e2e-$(echo "$TARGET" | tr '/' '_').log"
  START=$(date +%s)
  make "$TARGET" > "$LOG" 2>&1
  RC=$?
  END=$(date +%s)

  # 汇总行
  DONE=$(grep -oE 'DONE [0-9]+ tests(, [0-9]+ skipped)?(, [0-9]+ failures?)?' "$LOG" | tail -1)
  PASSN=$(grep -cE '^--- PASS: |^=== PASS: ' "$LOG" 2>/dev/null)
  FAILN=$(grep -cE '^--- FAIL: |^=== FAIL: ' "$LOG" 2>/dev/null)
  SKIPN=$(grep -cE '^=== SKIP: ' "$LOG" 2>/dev/null)

  printf '  耗时 %ds  rc=%d\n' "$((END-START))" "$RC"
  printf '  %s\n' "${DONE:-(没有 DONE 行)}"
  printf '  顶层 PASS=%s FAIL=%s SKIP=%s\n' "$PASSN" "$FAILN" "$SKIPN"

  if [ "$FAILN" -gt 0 ] 2>/dev/null; then
    echo "  --- 失败的测试 ---"
    grep -E '^(---|===) FAIL: ' "$LOG" | sed 's/^/      /' | head -20
    echo "  --- 失败原因(前 25 行)---"
    grep -E 'Error Trace|Error:|expected|actual|panic:|FATAL' "$LOG" | head -25 | cut -c1-180 | sed 's/^/      /'
  fi
  if [ "$SKIPN" -gt 0 ] 2>/dev/null; then
    echo "  --- 跳过的测试 ---"
    grep -A1 -E '^=== SKIP: ' "$LOG" | grep -vE '^--$' | cut -c1-170 | sed 's/^/      /' | head -16
  fi

  printf '%-24s rc=%-3s %s  PASS=%s FAIL=%s SKIP=%s  %ds\n' \
    "$TARGET" "$RC" "${DONE:-?}" "$PASSN" "$FAILN" "$SKIPN" "$((END-START))" >> "$SUMMARY"
  echo
done

echo "################ 总汇总 ################"
cat "$SUMMARY" | sed 's/^/  /'
