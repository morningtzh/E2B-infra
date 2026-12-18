#!/bin/bash
# 公共环境:所有测试脚本 source 它,不依赖 /tmp 下的临时文件。
#
#   E2B_ADMIN_TOKEN   从 k8s secret 实时读(重启后仍可用)
#   E2B_TEMPLATE_ID   从 api 实时查第一个 ready 的模板
#   E2B_TEAM          写死(实验环境只有一个干活的 team)
#
# team api-key 不在这里 —— 它的明文只在创建时返回一次,取不回来。
# 要用的话自己建一个:
#   kubectl -n e2b-experiment exec clickhouse-0 -- wget -q -O - --method=POST \
#     "--header=X-Admin-Token: $E2B_ADMIN_TOKEN" \
#     "--header=Content-Type: application/json" --body-data='{"name":"my-key"}' \
#     "$E2B_API/admin/teams/$E2B_TEAM/api-keys"
# 然后 export E2B_API_KEY=<返回的 key 字段>

export KUBECONFIG="${KUBECONFIG:-$HOME/.secrets/E2B/E2B-Cluster-kube.conf}"
export HTTPS_PROXY= HTTP_PROXY=
export E2B_NS="${E2B_NS:-e2b-experiment}"
export E2B_API="${E2B_API:-http://api.e2b-experiment.svc.cluster.local:3000}"
export E2B_TEAM="${E2B_TEAM:-29e4c6eb-7e6f-48f1-bd2a-d69111f2a974}"

K=$(command -v kubectl || echo /usr/bin/kubectl)

# admin token:实时从 secret 读
if [ -z "${E2B_ADMIN_TOKEN:-}" ]; then
  E2B_ADMIN_TOKEN=$("$K" -n "$E2B_NS" get secret e2b-api-secrets \
    -o jsonpath='{.data.admin-token}' 2>/dev/null | base64 -d)
  export E2B_ADMIN_TOKEN
fi
if [ ${#E2B_ADMIN_TOKEN} -lt 16 ]; then
  echo "env.sh: 取 admin token 失败 —— 检查 KUBECONFIG 和 secret e2b-api-secrets" >&2
  return 1 2>/dev/null || exit 1
fi

# 模板 ID:实时查。优先用别名含 smoke 的,否则取第一个
if [ -z "${E2B_TEMPLATE_ID:-}" ]; then
  E2B_TEMPLATE_ID=$("$K" -n "$E2B_NS" exec clickhouse-0 -- wget -q -O - \
    "--header=X-Admin-Token: $E2B_ADMIN_TOKEN" "--header=X-Team-ID: $E2B_TEAM" \
    --timeout=30 "$E2B_API/templates" 2>/dev/null \
    | python3 -c '
import sys, json
try: l = json.load(sys.stdin)
except Exception: sys.exit(0)
if not l: sys.exit(0)
pref = [t for t in l if any("smoke" in str(a) for a in (t.get("aliases") or []))]
print((pref or l)[0]["templateID"])
' 2>/dev/null)
  export E2B_TEMPLATE_ID
fi
if [ -z "$E2B_TEMPLATE_ID" ]; then
  echo "env.sh: 查模板失败 —— 集群里可能没有 ready 的模板" >&2
  return 1 2>/dev/null || exit 1
fi

echo "env.sh: ns=$E2B_NS  token=${#E2B_ADMIN_TOKEN}字符  template=$E2B_TEMPLATE_ID" >&2
